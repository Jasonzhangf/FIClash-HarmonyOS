#[cfg(all(target_os = "linux", not(target_env = "ohos")))]
mod linux;
#[cfg(target_os = "macos")]
mod macos;
#[cfg(any(
    target_env = "ohos",
    not(any(target_os = "linux", target_os = "macos", windows))
))]
mod unsupported;
#[cfg(windows)]
mod windows;

#[cfg(all(target_os = "linux", not(target_env = "ohos")))]
pub use linux::{check_permission, request_permission, ssid};
#[cfg(target_os = "macos")]
pub use macos::{check_permission, request_permission, ssid};
#[cfg(any(
    target_env = "ohos",
    not(any(target_os = "linux", target_os = "macos", windows))
))]
pub use unsupported::{check_permission, request_permission, ssid};
#[cfg(windows)]
pub use windows::{check_permission, request_permission, ssid};

#[cfg(any(
    all(target_os = "linux", not(target_env = "ohos")),
    target_os = "macos"
))]
fn non_empty(ssid: Option<String>) -> Option<String> {
    ssid.filter(|ssid| !ssid.is_empty())
}
