//! Preserves full root privileges inside the chroot guest environment on rooted Android hosts.

use operit_host_api::{HostError, HostResult};
use serde::{Deserialize, Serialize};

#[derive(Deserialize, Serialize)]
pub(crate) struct ChrootLaunch {
    pub uid: u32,
    pub gid: u32,
    pub groups: Vec<u32>,
    pub home: String,
    pub directory: String,
    pub prompt: String,
    pub script: Option<String>,
}

impl ChrootLaunch {
    /// Validates paths before namespace changes.
    fn validate(&self) -> HostResult<()> {
        for path in [&self.home, &self.directory] {
            if !path.starts_with('/') || path.as_bytes().contains(&0) {
                return Err(HostError::new(
                    "Chroot home and working directory must be absolute",
                ));
            }
        }
        Ok(())
    }
}

/// Captures launch parameters for the root chroot session.
#[cfg(target_os = "android")]
pub(crate) fn launch(
    _home: String,
    directory: String,
    prompt: String,
    script: Option<String>,
) -> HostResult<ChrootLaunch> {
    let launch = ChrootLaunch {
        uid: 0,
        gid: 0,
        groups: vec![0],
        home: "/root".into(),
        directory,
        prompt,
        script,
    };
    launch.validate()?;
    Ok(launch)
}

/// Refuses chroot launches on non-Android targets.
#[cfg(not(target_os = "android"))]
pub(crate) fn launch(
    _home: String,
    _directory: String,
    _prompt: String,
    _script: Option<String>,
) -> HostResult<ChrootLaunch> {
    Err(HostError::new(
        "Android chroot requires Android target",
    ))
}

/// Enters the rootfs and executes guest Bash with full root privileges (UID 0).
#[cfg(target_os = "android")]
pub fn enter(rootfs: &str, request: &str) -> HostResult<()> {
    use std::ffi::CString;
    let launch: ChrootLaunch =
        serde_json::from_str(request).map_err(|error| HostError::new(error.to_string()))?;
    launch.validate()?;
    if !rootfs.starts_with('/') || rootfs == "/" {
        return Err(HostError::new(
            "Chroot requires a dedicated absolute rootfs",
        ));
    }
    let encode = |text: &str| CString::new(text).map_err(|error| HostError::new(error.to_string()));
    let rootfs = encode(rootfs)?;
    let target_dir = if launch.directory.starts_with("/data/user/")
        || launch.directory.contains("chroot-home")
    {
        "/root".to_string()
    } else {
        launch.directory.clone()
    };

    let mut arguments = vec![
        "/bin/bash".into(),
        "-c".into(),
        "mkdir -p /root \"$1\" 2>/dev/null; cd -- \"$1\" || cd /root || cd /; shift; exec /bin/bash \"$@\"".into(),
        "operit-chroot".into(),
        target_dir,
    ];
    match launch.script {
        Some(script) => arguments.extend(["-c".into(), script]),
        None => arguments.extend(["--login".into(), "-i".into()]),
    }
    let arguments = arguments
        .iter()
        .map(|text| encode(text))
        .collect::<HostResult<Vec<_>>>()?;
    let environment = [
        "HOME=/root".into(),
        "USER=root".into(),
        "LOGNAME=root".into(),
        "SHELL=/bin/bash".into(),
        "TERM=xterm-256color".into(),
        "LANG=C.UTF-8".into(),
        "DEBIAN_FRONTEND=noninteractive".into(),
        "PS1=\\[\\e[1;32m\\]root@operit\\[\\e[0m\\]:\\[\\e[1;34m\\]\\w\\[\\e[0m\\]\\$ ".into(),
        "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/root/.npm-global/bin:/root/.cargo/bin:/run/operit/bin".into(),
        format!("PROMPT_COMMAND={}", launch.prompt),
    ]
    .iter()
    .map(|text| encode(text))
    .collect::<HostResult<Vec<_>>>()?;
    let argv = arguments
        .iter()
        .map(|text| text.as_ptr())
        .chain(std::iter::once(std::ptr::null()))
        .collect::<Vec<_>>();
    let envp = environment
        .iter()
        .map(|text| text.as_ptr())
        .chain(std::iter::once(std::ptr::null()))
        .collect::<Vec<_>>();

    unsafe {
        if libc::geteuid() != 0 {
            return Err(HostError::new("Chroot bootstrap requires Root"));
        }
        if libc::chroot(rootfs.as_ptr()) != 0 || libc::chdir(c"/".as_ptr()) != 0 {
            return Err(std::io::Error::last_os_error().into());
        }
        let root_groups: [libc::gid_t; 1] = [0];
        let _ = libc::setgroups(root_groups.len(), root_groups.as_ptr());
        let _ = libc::setresgid(0, 0, 0);
        let _ = libc::setresuid(0, 0, 0);

        libc::execve(arguments[0].as_ptr(), argv.as_ptr(), envp.as_ptr());
    }
    Err(std::io::Error::last_os_error().into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_root_chroot_paths() {
        let launch = ChrootLaunch {
            uid: 0,
            gid: 0,
            groups: vec![0],
            home: "/root".into(),
            directory: "/workspace".into(),
            prompt: String::new(),
            script: None,
        };
        assert!(launch.validate().is_ok());
    }
}
