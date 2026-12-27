//! Why a SQLite database cannot be opened, in terms of what to do about it.
//!
//! The database is shared through its directory's group, so "permission
//! denied" nearly always means one of two things: the user is not in that
//! group, or they were added to it after logging in. A process's groups are
//! fixed at login, and SSH connection sharing makes a fresh-looking `ssh`
//! reuse an old login, so the second looks identical to the first from the
//! outside. Only this process can tell them apart: `/etc/group` says who is in
//! the group, `getgroups` says whether this session has it.

use std::ffi::{CStr, CString};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

const SEARCH: u32 = 0o1;
const WRITE: u32 = 0o2;
const READ: u32 = 0o4;

/// The facts a hint is made from, gathered so the wording can be tested
/// without a second user or group on the machine.
#[derive(Debug)]
pub(crate) struct Denied<'a> {
    /// The first directory or file in the way.
    pub blocker: &'a Path,
    pub mode: u32,
    pub owner: &'a str,
    pub group: &'a str,
    /// What was needed of it: some of `SEARCH`, `WRITE` and `READ`.
    pub need: u32,
    pub user: &'a str,
    /// Whether this process has the group.
    pub in_session: bool,
    /// Whether the account has it, as a new login would.
    pub in_account: bool,
}

/// Explains why this process cannot open or create the database at `path`,
/// or returns `None` when it cannot work out anything useful.
pub(crate) fn explain(path: &Path) -> Option<String> {
    let (blocker, need) = blocker(path)?;
    let meta = std::fs::metadata(&blocker).ok()?;
    let uid = unsafe { libc::getuid() };

    // The owner's bits are what apply to the owner; nothing about groups
    // would help, and this is not a case the installer ever sets up.
    if meta.uid() == uid {
        return None;
    }

    let (user, primary) = user_entry(uid)?;
    let gid = meta.gid();
    let group = group_name(gid).unwrap_or_else(|| gid.to_string());
    let owner = user_entry(meta.uid())
        .map(|(name, _)| name)
        .unwrap_or_else(|| meta.uid().to_string());

    hint(&Denied {
        blocker: &blocker,
        mode: meta.mode() & 0o7777,
        owner: &owner,
        group: &group,
        need,
        user: &user,
        in_session: session_groups().contains(&gid),
        in_account: primary == gid || account_groups(&user, primary).contains(&gid),
    })
}

/// The wording, for each way group access can fall short.
pub(crate) fn hint(d: &Denied) -> Option<String> {
    let Denied {
        blocker,
        mode,
        owner,
        group,
        need,
        user,
        ..
    } = d;
    let blocker = blocker.display();

    if (mode >> 3) & need != *need {
        return Some(format!(
            "{blocker} is mode {mode:o}, owned by {owner}:{group}, which does not give its group \
             enough access, so being in {group} would not help. An administrator needs to fix \
             its mode; the installer makes /var/lib/starfish 2770 and the database 660."
        ));
    }

    match (d.in_session, d.in_account) {
        // Group access is enough and this process has the group, so the cause
        // is something this cannot see, such as an ACL or AppArmor.
        (true, _) => None,
        (false, true) => Some(format!(
            "{blocker} belongs to the group {group}, and {user} is a member, but this login \
             session started before {user} was added to it, so it does not have the group yet. \
             Log in again, or run `newgrp {group}` to start a shell that has it. If SSH shares \
             connections (ControlMaster), a new `ssh` reuses the old login until \
             `ssh -O exit <host>` closes it."
        )),
        (false, false) => Some(format!(
            "{blocker} belongs to the group {group}, and {user} is not a member. Ask an \
             administrator to run `sudo adduser {user} {group}`, then log in again."
        )),
    }
}

/// The first path on the way to `path` this process lacks access to, and the
/// access it needed: search on each directory, then read and write on the
/// file, or write on its directory to create it.
fn blocker(path: &Path) -> Option<(PathBuf, u32)> {
    let parent = match path.parent() {
        Some(p) if !p.as_os_str().is_empty() => p,
        _ => Path::new("."),
    };

    let mut dirs: Vec<&Path> = parent.ancestors().collect();
    dirs.reverse();

    for dir in dirs {
        if !dir.as_os_str().is_empty() && !can(dir, SEARCH) {
            return Some((dir.to_path_buf(), SEARCH));
        }
    }

    if path.exists() {
        (!can(path, READ | WRITE)).then(|| (path.to_path_buf(), READ | WRITE))
    } else {
        (!can(parent, WRITE | SEARCH)).then(|| (parent.to_path_buf(), WRITE | SEARCH))
    }
}

fn can(path: &Path, need: u32) -> bool {
    let Ok(c) = CString::new(path.as_os_str().as_bytes()) else {
        return false;
    };
    let mut mode = 0;
    if need & READ != 0 {
        mode |= libc::R_OK;
    }
    if need & WRITE != 0 {
        mode |= libc::W_OK;
    }
    if need & SEARCH != 0 {
        mode |= libc::X_OK;
    }

    unsafe { libc::access(c.as_ptr(), mode) == 0 }
}

/// The login name and primary group of `uid`.
fn user_entry(uid: libc::uid_t) -> Option<(String, libc::gid_t)> {
    let mut buf = vec![0 as libc::c_char; 64 * 1024];
    let mut pwd: libc::passwd = unsafe { std::mem::zeroed() };
    let mut result = std::ptr::null_mut();

    let rc = unsafe { libc::getpwuid_r(uid, &mut pwd, buf.as_mut_ptr(), buf.len(), &mut result) };
    if rc != 0 || result.is_null() {
        return None;
    }

    let name = unsafe { CStr::from_ptr(pwd.pw_name) }
        .to_string_lossy()
        .into_owned();
    Some((name, pwd.pw_gid))
}

fn group_name(gid: libc::gid_t) -> Option<String> {
    let mut buf = vec![0 as libc::c_char; 64 * 1024];
    let mut grp: libc::group = unsafe { std::mem::zeroed() };
    let mut result = std::ptr::null_mut();

    let rc = unsafe { libc::getgrgid_r(gid, &mut grp, buf.as_mut_ptr(), buf.len(), &mut result) };
    if rc != 0 || result.is_null() {
        return None;
    }

    Some(
        unsafe { CStr::from_ptr(grp.gr_name) }
            .to_string_lossy()
            .into_owned(),
    )
}

/// The groups this process has: what it got at login.
fn session_groups() -> Vec<libc::gid_t> {
    let n = unsafe { libc::getgroups(0, std::ptr::null_mut()) };
    let mut groups = vec![0; n.max(0) as usize];
    let n = unsafe { libc::getgroups(groups.len() as libc::c_int, groups.as_mut_ptr()) };

    groups.truncate(n.max(0) as usize);
    groups.push(unsafe { libc::getegid() });
    groups
}

/// The groups `user` would get at a new login, through NSS like `id` does.
fn account_groups(user: &str, primary: libc::gid_t) -> Vec<libc::gid_t> {
    let Ok(name) = CString::new(user) else {
        return Vec::new();
    };
    let mut n: libc::c_int = 256;

    loop {
        // macOS declares the groups as c_int rather than gid_t.
        #[cfg(target_os = "macos")]
        let (rc, groups) = {
            let mut groups = vec![0 as libc::c_int; n as usize];
            let rc = unsafe {
                libc::getgrouplist(
                    name.as_ptr(),
                    primary as libc::c_int,
                    groups.as_mut_ptr(),
                    &mut n,
                )
            };
            (
                rc,
                groups
                    .into_iter()
                    .map(|g| g as libc::gid_t)
                    .collect::<Vec<_>>(),
            )
        };
        #[cfg(not(target_os = "macos"))]
        let (rc, groups) = {
            let mut groups = vec![0 as libc::gid_t; n as usize];
            let rc =
                unsafe { libc::getgrouplist(name.as_ptr(), primary, groups.as_mut_ptr(), &mut n) };
            (rc, groups)
        };

        if rc >= 0 {
            let mut groups = groups;
            groups.truncate(n.max(0) as usize);
            return groups;
        }

        // Too small: Linux has set `n` to the size needed; macOS has not.
        n = if n as usize > groups.len() {
            n
        } else {
            n.saturating_mul(2)
        };
        if n > 65536 {
            return Vec::new();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn denied(mode: u32, in_session: bool, in_account: bool) -> Option<String> {
        hint(&Denied {
            blocker: Path::new("/var/lib/starfish"),
            mode,
            owner: "starfishd",
            group: "starfish-admins",
            need: SEARCH,
            user: "ada",
            in_session,
            in_account,
        })
    }

    #[test]
    fn says_to_log_in_again_when_only_the_account_has_the_group() {
        let hint = denied(0o2770, false, true).unwrap();

        assert!(hint.contains("ada is a member"), "{hint}");
        assert!(hint.contains("newgrp starfish-admins"), "{hint}");
        assert!(hint.contains("ssh -O exit"), "{hint}");
    }

    #[test]
    fn says_to_join_the_group_when_the_account_lacks_it() {
        let hint = denied(0o2770, false, false).unwrap();

        assert!(hint.contains("ada is not a member"), "{hint}");
        assert!(hint.contains("sudo adduser ada starfish-admins"), "{hint}");
    }

    #[test]
    fn says_the_mode_is_wrong_when_the_group_would_not_help() {
        let hint = denied(0o2700, false, false).unwrap();

        assert!(hint.contains("mode 2700"), "{hint}");
        assert!(hint.contains("would not help"), "{hint}");
    }

    #[test]
    fn says_nothing_when_the_session_already_has_the_group() {
        assert!(denied(0o2770, true, true).is_none());
    }

    #[test]
    fn finds_the_directory_in_the_way() {
        // Root passes every access check, so there is nothing to find.
        if unsafe { libc::getuid() } == 0 {
            return;
        }

        let dir = std::env::temp_dir().join(format!("starfish-access-test-{}", std::process::id()));
        let locked = dir.join("locked");
        std::fs::create_dir_all(&locked).unwrap();

        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o000)).unwrap();

        let found = blocker(&locked.join("starfish.db"));

        std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::remove_dir_all(&dir).unwrap();

        assert_eq!(found, Some((locked, SEARCH)));
    }

    #[test]
    fn finds_nothing_in_the_way_of_a_reachable_path() {
        let dir = std::env::temp_dir();

        assert_eq!(blocker(&dir.join("starfish-access-test-none.db")), None);
    }
}
