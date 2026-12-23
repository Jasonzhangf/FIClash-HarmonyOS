#[cfg(any(windows, test))]
#[cfg_attr(not(windows), allow(dead_code))]
mod entries;
#[cfg(any(all(target_os = "linux", not(target_env = "ohos")), all(test, unix)))]
#[cfg_attr(
    not(all(target_os = "linux", not(target_env = "ohos"))),
    allow(dead_code)
)]
mod linux;
#[cfg(target_os = "macos")]
mod macos;
#[cfg(windows)]
mod windows;

#[cfg(all(target_os = "linux", not(target_env = "ohos")))]
use linux as platform;
#[cfg(target_os = "macos")]
use macos as platform;
#[cfg(windows)]
use windows as platform;

#[cfg(any(
    target_env = "ohos",
    not(any(target_os = "linux", target_os = "macos", windows))
))]
mod platform {
    pub fn autostart_enabled(_id: &str, _executable: &str) -> bool {
        false
    }

    pub fn set_autostart(
        _id: &str,
        _display_name: &str,
        _executable: &str,
        _enabled: bool,
    ) -> bool {
        false
    }
}

pub fn autostart_enabled(id: &str, executable: &str) -> bool {
    platform::autostart_enabled(id, executable)
}

pub fn set_autostart(id: &str, display_name: &str, executable: &str, enabled: bool) -> bool {
    platform::set_autostart(id, display_name, executable, enabled)
}

pub fn register_url_scheme(scheme: &str, executable: &str) -> bool {
    #[cfg(windows)]
    return windows::register_url_scheme(scheme, executable);
    #[cfg(not(windows))]
    {
        let _ = (scheme, executable);
        false
    }
}

pub fn read_local_machine_dword(key: &str, value: &str) -> Option<u32> {
    #[cfg(windows)]
    return windows::read_local_machine_dword(key, value);
    #[cfg(not(windows))]
    {
        let _ = (key, value);
        None
    }
}

pub fn program_files_dir() -> Option<String> {
    #[cfg(windows)]
    return windows::program_files_dir();
    #[cfg(not(windows))]
    None
}
