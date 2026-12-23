#[cfg(any(
    all(target_os = "linux", not(target_env = "ohos")),
    target_os = "macos",
    test
))]
mod command;
#[cfg(any(all(target_os = "linux", not(target_env = "ohos")), all(test, unix)))]
#[cfg_attr(
    not(all(target_os = "linux", not(target_env = "ohos"))),
    allow(dead_code)
)]
mod linux;
#[cfg(any(target_os = "macos", test))]
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
mod macos;
#[cfg(any(
    all(target_os = "linux", not(target_env = "ohos")),
    target_os = "macos",
    windows
))]
mod pac;
#[cfg(windows)]
mod windows;
#[cfg(any(windows, test))]
mod wininet;

use crate::api::proxy::ProxyCommand;

const PROXY_HOST: &str = "127.0.0.1";

/// WinINet's entry for hosts without a dot, kept in a list that may come from
/// Windows; networksetup and the Linux settings would take it for a host.
#[cfg(any(
    all(target_os = "linux", not(target_env = "ohos")),
    target_os = "macos",
    test
))]
fn without_wininet_local(bypass_domain: &[String]) -> Vec<&str> {
    bypass_domain
        .iter()
        .map(String::as_str)
        .filter(|domain| domain.trim() != "<local>")
        .collect()
}
const PAC_PATH: &str = "/flclash.pac";
const PAC_PORT_PLACEHOLDER: &str = "%mixed-port%";

/// What the system proxy points at: the mixed port itself, or a PAC script
/// served from this process.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Target<'a> {
    Manual {
        port: u16,
        bypass_domain: &'a [String],
    },
    Pac {
        url: String,
    },
}

fn target<'a>(
    port: u32,
    bypass_domain: &'a [String],
    pac_script: Option<&str>,
) -> Option<Target<'a>> {
    let port = u16::try_from(port).ok().filter(|&port| port != 0)?;
    Some(match pac_script {
        None => Target::Manual {
            port,
            bypass_domain,
        },
        Some(script) => {
            let script = script.replace(PAC_PORT_PLACEHOLDER, &port.to_string());
            Target::Pac {
                url: platform::serve_pac(script)?,
            }
        }
    })
}

#[cfg(not(all(target_os = "linux", not(target_env = "ohos"))))]
pub fn start(port: u32, bypass_domain: &[String], pac_script: Option<&str>) -> bool {
    target(port, bypass_domain, pac_script).is_some_and(|target| platform::start(&target))
}

#[cfg(not(all(target_os = "linux", not(target_env = "ohos"))))]
pub fn stop() -> bool {
    platform::stop()
}

#[cfg(all(target_os = "linux", not(target_env = "ohos")))]
pub fn start(_port: u32, _bypass_domain: &[String], _pac_script: Option<&str>) -> bool {
    false
}

#[cfg(all(target_os = "linux", not(target_env = "ohos")))]
pub fn stop() -> bool {
    false
}

#[cfg(all(target_os = "linux", not(target_env = "ohos")))]
pub fn plan_start(
    port: u32,
    bypass_domain: &[String],
    pac_script: Option<&str>,
) -> Option<Vec<ProxyCommand>> {
    linux::start_plan(&target(port, bypass_domain, pac_script)?)
}

#[cfg(all(target_os = "linux", not(target_env = "ohos")))]
pub fn plan_stop() -> Option<Vec<ProxyCommand>> {
    linux::stop_plan()
}

#[cfg(not(all(target_os = "linux", not(target_env = "ohos"))))]
pub fn plan_start(
    _port: u32,
    _bypass_domain: &[String],
    _pac_script: Option<&str>,
) -> Option<Vec<ProxyCommand>> {
    None
}

#[cfg(not(all(target_os = "linux", not(target_env = "ohos"))))]
pub fn plan_stop() -> Option<Vec<ProxyCommand>> {
    None
}

#[cfg(any(
    all(target_os = "linux", not(target_env = "ohos")),
    target_os = "macos",
    windows
))]
mod platform {
    #[cfg(target_os = "macos")]
    pub use super::macos::{start, stop};
    pub use super::pac::serve as serve_pac;
    #[cfg(windows)]
    pub use super::windows::{start, stop};
}

#[cfg(any(
    target_env = "ohos",
    not(any(target_os = "linux", target_os = "macos", windows))
))]
mod platform {
    pub fn serve_pac(_script: String) -> Option<String> {
        None
    }

    pub fn start(_target: &super::Target) -> bool {
        false
    }

    pub fn stop() -> bool {
        false
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn rejects_ports_outside_the_tcp_port_range() {
        assert!(super::target(0, &[], None).is_none());
        assert!(super::target(65536, &[], None).is_none());
        assert!(super::target(0, &[], Some("")).is_none());
        assert!(super::target(65535, &[], None).is_some());
    }
}
