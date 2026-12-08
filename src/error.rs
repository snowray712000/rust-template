//! API 錯誤：一律回 JSON `{ "error": "訊息" }` 加適當的 HTTP status（不回 200 再靠內容判斷）。

use axum::{
    Json,
    http::StatusCode,
    response::{IntoResponse, Response},
};
use serde_json::json;

#[derive(Debug, Clone, PartialEq)]
pub struct ApiError {
    pub status: StatusCode,
    pub message: String,
}

impl ApiError {
    pub fn new(status: StatusCode, message: impl Into<String>) -> Self {
        Self { status, message: message.into() }
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        (self.status, Json(json!({ "error": self.message }))).into_response()
    }
}

pub fn err(status: StatusCode, message: impl Into<String>) -> ApiError {
    ApiError::new(status, message)
}
