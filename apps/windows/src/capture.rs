use crate::logger;
use crate::video::{PacedH264Sender, VideoControl};
use bytes::Bytes;
use openh264::encoder::{Encoder, EncoderConfig, FrameType, SpsPpsStrategy};
use openh264::formats::YUVBuffer;
use openh264::{OpenH264API, Timestamp};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};
use webrtc::track::track_local::track_local_static_rtp::TrackLocalStaticRTP;

#[derive(Debug, Clone)]
pub struct CaptureSpec {
    pub max_long_edge: u32,
    pub target_fps: u32,
    pub idle_fps: u32,
    pub composite_cursor: bool,
    pub bitrate_bps: u32,
}

impl Default for CaptureSpec {
    fn default() -> Self {
        Self {
            max_long_edge: 1280,
            target_fps: 10,
            idle_fps: 3,
            composite_cursor: true,
            bitrate_bps: 1_200_000,
        }
    }
}

/// Compute even target capture dimensions preserving aspect ratio.
pub fn compute_scaled_dimensions(src_w: u32, src_h: u32, max_long_edge: u32) -> (u32, u32) {
    let sw = src_w.max(2) as f64;
    let sh = src_h.max(2) as f64;
    let long = sw.max(sh);
    let scale = (max_long_edge as f64 / long).min(1.0);
    let tw = (((sw * scale).round() as u32) & !1).max(320);
    let th = (((sh * scale).round() as u32) & !1).max(180);
    (tw, th)
}

/// Convert BGRA top-down buffer (`src_w x src_h`, row stride `src_stride`) into scaled I420 (YUV420p) buffer (`dst_w x dst_h`).
pub fn bgra_to_scaled_i420(
    src: &[u8],
    src_w: usize,
    src_h: usize,
    src_stride: usize,
    dst_w: usize,
    dst_h: usize,
    out_yuv: &mut Vec<u8>,
) {
    let y_size = dst_w * dst_h;
    let uv_w = dst_w / 2;
    let uv_h = dst_h / 2;
    let uv_size = uv_w * uv_h;
    out_yuv.resize(y_size + uv_size * 2, 0);

    let (y_plane, uv_planes) = out_yuv.split_at_mut(y_size);
    let (u_plane, v_plane) = uv_planes.split_at_mut(uv_size);

    for dy in 0..dst_h {
        let sy = (dy * src_h) / dst_h;
        let row_off = sy * src_stride;
        let y_row = dy * dst_w;
        for dx in 0..dst_w {
            let sx = (dx * src_w) / dst_w;
            let idx = row_off + sx * 4;
            if idx + 2 >= src.len() {
                continue;
            }
            let b = src[idx] as i32;
            let g = src[idx + 1] as i32;
            let r = src[idx + 2] as i32;

            let y = ((66 * r + 129 * g + 25 * b + 128) >> 8) + 16;
            y_plane[y_row + dx] = y.clamp(0, 255) as u8;

            if (dy & 1) == 0 && (dx & 1) == 0 {
                let u = ((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128;
                let v = ((112 * r - 94 * g - 18 * b + 128) >> 8) + 128;
                let uv_idx = (dy / 2) * uv_w + (dx / 2);
                u_plane[uv_idx] = u.clamp(0, 255) as u8;
                v_plane[uv_idx] = v.clamp(0, 255) as u8;
            }
        }
    }
}

pub struct ScreenCapturePipeline {
    stop_flag: Arc<AtomicBool>,
    width: u32,
    height: u32,
    worker: Option<JoinHandle<()>>,
}

impl ScreenCapturePipeline {
    pub fn start(video_track: Arc<TrackLocalStaticRTP>, control: Arc<VideoControl>) -> Self {
        let spec = CaptureSpec::default();
        let (phys_w, phys_h) = primary_display_resolution();
        let (target_w, target_h) =
            compute_scaled_dimensions(phys_w, phys_h, spec.max_long_edge);
        let stop_flag = Arc::new(AtomicBool::new(false));
        let stop_clone = Arc::clone(&stop_flag);
        let rt_handle = tokio::runtime::Handle::current();

        let worker = thread::Builder::new()
            .name("heydive-capture".to_string())
            .spawn(move || {
                run_capture_loop(
                    video_track,
                    control,
                    rt_handle,
                    stop_clone,
                    target_w,
                    target_h,
                    spec,
                );
            })
            .ok();

        logger::info(
            "capture.started",
            &[
                ("phys", &format!("{}x{}", phys_w, phys_h)),
                ("encoded", &format!("{}x{}", target_w, target_h)),
            ],
        );

        Self {
            stop_flag,
            width: target_w,
            height: target_h,
            worker,
        }
    }

    pub fn dimensions(&self) -> (u32, u32) {
        (self.width, self.height)
    }

    pub fn stop(mut self) {
        self.stop_flag.store(true, Ordering::Relaxed);
        if let Some(h) = self.worker.take() {
            let _ = thread::Builder::new()
                .name("heydive-capture-join".to_string())
                .spawn(move || {
                    let _ = h.join();
                });
        }
        logger::info("capture.stopped", &[]);
    }

    pub async fn stop_async(mut self) {
        self.stop_flag.store(true, Ordering::Relaxed);
        if let Some(h) = self.worker.take() {
            let res = tokio::time::timeout(
                Duration::from_secs(2),
                tokio::task::spawn_blocking(move || {
                    let _ = h.join();
                }),
            )
            .await;
            if res.is_err() {
                logger::warn("capture.stop_timeout", &[]);
            }
        }
        logger::info("capture.stopped", &[]);
    }
}

impl Drop for ScreenCapturePipeline {
    fn drop(&mut self) {
        self.stop_flag.store(true, Ordering::Relaxed);
    }
}

#[cfg(windows)]
fn primary_display_resolution() -> (u32, u32) {
    use windows::Win32::UI::WindowsAndMessaging::{GetSystemMetrics, SM_CXSCREEN, SM_CYSCREEN};
    unsafe {
        let w = GetSystemMetrics(SM_CXSCREEN).max(640) as u32;
        let h = GetSystemMetrics(SM_CYSCREEN).max(360) as u32;
        (w, h)
    }
}

#[cfg(not(windows))]
fn primary_display_resolution() -> (u32, u32) {
    (1280, 720)
}

#[cfg(windows)]
struct DxgiDuplicator {
    device: windows::Win32::Graphics::Direct3D11::ID3D11Device,
    context: windows::Win32::Graphics::Direct3D11::ID3D11DeviceContext,
    duplication: windows::Win32::Graphics::Dxgi::IDXGIOutputDuplication,
    staging: Option<windows::Win32::Graphics::Direct3D11::ID3D11Texture2D>,
    width: u32,
    height: u32,
}

#[cfg(windows)]
impl DxgiDuplicator {
    fn new() -> Option<Self> {
        use windows::core::Interface;
        use windows::Win32::Graphics::Direct3D::{D3D_DRIVER_TYPE_HARDWARE, D3D_FEATURE_LEVEL_11_0};
        use windows::Win32::Graphics::Direct3D11::{
            D3D11CreateDevice, ID3D11Device, ID3D11DeviceContext, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
            D3D11_SDK_VERSION,
        };
        use windows::Win32::Graphics::Dxgi::{IDXGIDevice, IDXGIOutput1};

        unsafe {
            let mut device: Option<ID3D11Device> = None;
            let mut context: Option<ID3D11DeviceContext> = None;
            let levels = [D3D_FEATURE_LEVEL_11_0];
            D3D11CreateDevice(
                None,
                D3D_DRIVER_TYPE_HARDWARE,
                None,
                D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                Some(&levels),
                D3D11_SDK_VERSION,
                Some(&mut device),
                None,
                Some(&mut context),
            )
            .ok()?;
            let device = device?;
            let context = context?;

            let dxgi_device: IDXGIDevice = device.cast().ok()?;
            let adapter = dxgi_device.GetAdapter().ok()?;
            let output = adapter.EnumOutputs(0).ok()?;
            let desc = output.GetDesc().ok()?;
            let width = (desc.DesktopCoordinates.right - desc.DesktopCoordinates.left).max(1) as u32;
            let height = (desc.DesktopCoordinates.bottom - desc.DesktopCoordinates.top).max(1) as u32;

            let output1: IDXGIOutput1 = output.cast().ok()?;
            let duplication = output1.DuplicateOutput(&device).ok()?;

            Some(Self {
                device,
                context,
                duplication,
                staging: None,
                width,
                height,
            })
        }
    }

    /// Acquire a frame into `buf` (BGRA, tightly packed `width * 4`).
    /// Returns `Ok(true)` if a new frame was captured, `Ok(false)` on timeout (no change), `Err(())` if device lost.
    fn capture_frame(&mut self, buf: &mut Vec<u8>, timeout_ms: u32) -> Result<bool, ()> {
        use windows::core::Interface;
        use windows::Win32::Graphics::Direct3D11::{
            ID3D11Texture2D, D3D11_CPU_ACCESS_READ, D3D11_MAPPED_SUBRESOURCE, D3D11_MAP_READ,
            D3D11_TEXTURE2D_DESC, D3D11_USAGE_STAGING,
        };
        use windows::Win32::Graphics::Dxgi::{
            DXGI_ERROR_WAIT_TIMEOUT, DXGI_OUTDUPL_FRAME_INFO,
        };

        unsafe {
            let mut frame_info = DXGI_OUTDUPL_FRAME_INFO::default();
            let mut resource = None;
            let hr = self
                .duplication
                .AcquireNextFrame(timeout_ms, &mut frame_info, &mut resource);
            if let Err(e) = hr {
                if e.code() == DXGI_ERROR_WAIT_TIMEOUT {
                    return Ok(false);
                }
                return Err(());
            }

            let Some(res) = resource else {
                let _ = self.duplication.ReleaseFrame();
                return Ok(false);
            };

            let tex: ID3D11Texture2D = match res.cast() {
                Ok(t) => t,
                Err(_) => {
                    let _ = self.duplication.ReleaseFrame();
                    return Err(());
                }
            };

            let mut desc = D3D11_TEXTURE2D_DESC::default();
            tex.GetDesc(&mut desc);
            if desc.Width != self.width || desc.Height != self.height {
                self.width = desc.Width;
                self.height = desc.Height;
                self.staging = None;
            }

            if self.staging.is_none() {
                let mut sdesc = desc;
                sdesc.Usage = D3D11_USAGE_STAGING;
                sdesc.BindFlags = 0;
                sdesc.CPUAccessFlags = D3D11_CPU_ACCESS_READ.0 as u32;
                sdesc.MiscFlags = 0;
                let mut stg = None;
                if self.device.CreateTexture2D(&sdesc, None, Some(&mut stg)).is_ok() {
                    self.staging = stg;
                }
            }

            let mut copied = false;
            if let Some(ref stg) = self.staging {
                self.context.CopyResource(stg, &tex);
                let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
                if self
                    .context
                    .Map(stg, 0, D3D11_MAP_READ, 0, Some(&mut mapped))
                    .is_ok()
                {
                    let row_bytes = (self.width * 4) as usize;
                    let total = row_bytes * self.height as usize;
                    buf.resize(total, 0);
                    let src_ptr = mapped.pData as *const u8;
                    let pitch = mapped.RowPitch as usize;
                    for y in 0..self.height as usize {
                        let src_row = std::slice::from_raw_parts(src_ptr.add(y * pitch), row_bytes);
                        let dst_row = &mut buf[y * row_bytes..(y + 1) * row_bytes];
                        dst_row.copy_from_slice(src_row);
                    }
                    self.context.Unmap(stg, 0);
                    copied = true;
                }
            }

            let _ = self.duplication.ReleaseFrame();
            Ok(copied)
        }
    }
}

#[cfg(windows)]
fn capture_gdi_fallback(buf: &mut Vec<u8>) -> Option<(u32, u32)> {
    use windows::Win32::Graphics::Gdi::{
        BitBlt, CreateCompatibleBitmap, CreateCompatibleDC, DeleteDC, DeleteObject, GetDC,
        GetDIBits, ReleaseDC, SelectObject, BITMAPINFO, BITMAPINFOHEADER, BI_RGB, DIB_RGB_COLORS,
        SRCCOPY,
    };
    use windows::Win32::UI::WindowsAndMessaging::{GetSystemMetrics, SM_CXSCREEN, SM_CYSCREEN};

    unsafe {
        let w = GetSystemMetrics(SM_CXSCREEN).max(1);
        let h = GetSystemMetrics(SM_CYSCREEN).max(1);
        let screen_dc = GetDC(None);
        if screen_dc.is_invalid() {
            return None;
        }
        let mem_dc = CreateCompatibleDC(screen_dc);
        let bmp = CreateCompatibleBitmap(screen_dc, w, h);
        let old = SelectObject(mem_dc, bmp);
        let ok = BitBlt(mem_dc, 0, 0, w, h, screen_dc, 0, 0, SRCCOPY).is_ok();

        let mut out_dims = None;
        if ok {
            let mut bmi = BITMAPINFO {
                bmiHeader: BITMAPINFOHEADER {
                    biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                    biWidth: w,
                    biHeight: -h, // top-down
                    biPlanes: 1,
                    biBitCount: 32,
                    biCompression: BI_RGB.0,
                    ..Default::default()
                },
                ..Default::default()
            };
            buf.resize((w * h * 4) as usize, 0);
            let lines = GetDIBits(
                mem_dc,
                bmp,
                0,
                h as u32,
                Some(buf.as_mut_ptr() as *mut _),
                &mut bmi,
                DIB_RGB_COLORS,
            );
            if lines > 0 {
                out_dims = Some((w as u32, h as u32));
            }
        }

        SelectObject(mem_dc, old);
        let _ = DeleteObject(bmp);
        let _ = DeleteDC(mem_dc);
        ReleaseDC(None, screen_dc);
        out_dims
    }
}

fn run_capture_loop(
    video_track: Arc<TrackLocalStaticRTP>,
    control: Arc<VideoControl>,
    rt: tokio::runtime::Handle,
    stop: Arc<AtomicBool>,
    target_w: u32,
    target_h: u32,
    spec: CaptureSpec,
) {
    let cfg = EncoderConfig::new()
        .max_frame_rate(spec.target_fps as f32)
        .set_bitrate_bps(spec.bitrate_bps)
        .sps_pps_strategy(SpsPpsStrategy::ConstantId);
    let Ok(mut encoder) = Encoder::with_api_config(OpenH264API::from_source(), cfg) else {
        logger::error("capture.openh264_init_failed", &[]);
        return;
    };
    let mut sender = PacedH264Sender::new(video_track);

    #[cfg(windows)]
    let mut dxgi = DxgiDuplicator::new();
    #[cfg(windows)]
    let backend = if dxgi.is_some() { "dxgi" } else { "gdi" };
    #[cfg(not(windows))]
    let backend = "none";
    logger::info("capture.backend", &[("name", backend)]);

    let mut bgra_buf: Vec<u8> = Vec::new();
    let mut yuv_buf: Vec<u8> = Vec::new();
    let active_interval = Duration::from_millis(1000 / spec.target_fps.max(1) as u64);
    let idle_interval = Duration::from_millis(1000 / spec.idle_fps.max(1) as u64);
    let started = Instant::now();
    let mut last_send = started.checked_sub(active_interval).unwrap_or(started);
    let mut last_keyframe: Option<Instant> = None;
    let mut last_report = started;
    let mut last_dims: (u32, u32) = (target_w, target_h);
    let (mut frames, mut keyframes, mut bytes) = (0u64, 0u64, 0u64);

    while !stop.load(Ordering::Relaxed) {
        // Nothing can be delivered before the transport is up; encoding then would only make
        // the peer start mid-stream on frames it has no reference for.
        if !control.is_live() {
            thread::sleep(Duration::from_millis(30));
            continue;
        }

        #[allow(unused_mut)]
        let mut got_new_frame = false;

        #[cfg(windows)]
        {
            if let Some(ref mut dup) = dxgi {
                match dup.capture_frame(&mut bgra_buf, 60) {
                    Ok(true) => {
                        got_new_frame = true;
                        last_dims = (dup.width, dup.height);
                    }
                    Ok(false) => {}
                    Err(()) => {
                        dxgi = DxgiDuplicator::new();
                    }
                }
            }
            // Without desktop duplication GDI is the only source, so it has to be polled for
            // every frame; with it, GDI just provides the very first picture.
            let poll_gdi = dxgi.is_none() && last_send.elapsed() >= active_interval;
            if !got_new_frame && (poll_gdi || bgra_buf.is_empty()) {
                if let Some(d) = capture_gdi_fallback(&mut bgra_buf) {
                    got_new_frame = true;
                    last_dims = d;
                }
            }
        }

        let elapsed = last_send.elapsed();
        let should_encode = if got_new_frame {
            elapsed >= active_interval
        } else {
            !bgra_buf.is_empty() && elapsed >= idle_interval
        };

        let (sw, sh) = last_dims;
        if should_encode && bgra_buf.len() == sw as usize * sh as usize * 4 {
            bgra_to_scaled_i420(
                &bgra_buf,
                sw as usize,
                sh as usize,
                (sw * 4) as usize,
                target_w as usize,
                target_h as usize,
                &mut yuv_buf,
            );
            let yuv = YUVBuffer::from_vec(yuv_buf.clone(), target_w as usize, target_h as usize);
            if control.take_keyframe_due(last_keyframe.map(|at| at.elapsed())) {
                encoder.force_intra_frame();
            }
            // Rate control needs real timestamps.
            let at = Timestamp::from_millis(started.elapsed().as_millis() as u64);
            if let Ok(bitstream) = encoder.encode_at(&yuv, at) {
                let is_keyframe = matches!(bitstream.frame_type(), FrameType::IDR);
                let nal_bytes = bitstream.to_vec();
                if !nal_bytes.is_empty() {
                    let since_previous = last_send.elapsed().min(Duration::from_secs(1));
                    last_send = Instant::now();
                    if is_keyframe {
                        last_keyframe = Some(last_send);
                        keyframes += 1;
                    }
                    frames += 1;
                    bytes += nal_bytes.len() as u64;
                    rt.block_on(sender.send(Bytes::from(nal_bytes), since_previous));
                }
            }
        } else {
            thread::sleep(Duration::from_millis(15));
        }

        if last_report.elapsed() >= Duration::from_secs(10) {
            last_report = Instant::now();
            let (pli, nack) = control.feedback_counts();
            logger::info(
                "video.stats",
                &[
                    ("frames", &frames.to_string()),
                    ("keyframes", &keyframes.to_string()),
                    ("bytes", &bytes.to_string()),
                    ("pli", &pli.to_string()),
                    ("nack", &nack.to_string()),
                ],
            );
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_compute_scaled_dimensions_preserves_even_aspect() {
        let (w, h) = compute_scaled_dimensions(2560, 1440, 1280);
        assert_eq!((w, h), (1280, 720));
        assert_eq!(w % 2, 0);
        assert_eq!(h % 2, 0);

        let (w2, h2) = compute_scaled_dimensions(1920, 1080, 1280);
        assert_eq!((w2, h2), (1280, 720));
    }
}
