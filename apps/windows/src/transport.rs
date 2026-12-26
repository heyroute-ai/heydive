use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SessionBootstrapRequest {
    pub platform: String,
    pub provider: String,
    pub endpoint: String,
    pub width: u32,
    pub height: u32,
}
