#[derive(Debug, Clone)]
pub struct CaptureSpec {
    pub target_width: u32,
    pub target_height: u32,
    pub target_fps: u32,
    pub composite_cursor: bool,
}

impl Default for CaptureSpec {
    fn default() -> Self {
        Self {
            target_width: 1440,
            target_height: 900,
            target_fps: 30,
            composite_cursor: true,
        }
    }
}
