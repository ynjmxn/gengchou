use std::path::{Path, PathBuf};
use std::thread;
use std::time::Duration;

mod atomic_file;

const UPDATE_READY_ENV: &str = "GENGCHOU_UPDATE_READY_FILE";
const UPDATE_TEST_READY_DIR_ENV: &str = "GENGCHOU_UPDATE_TEST_READY_DIR";
const UPDATE_READY_CONTENT: &[u8] = b"Gengchou update ready\n";

fn normalize_path(path: &Path) -> String {
    let absolute = std::path::absolute(path).unwrap_or_else(|_| path.to_path_buf());
    absolute
        .to_string_lossy()
        .replace('/', "\\")
        .trim_end_matches('\\')
        .to_ascii_lowercase()
}

fn ready_path_is_allowed(ready_path: &Path, ready_dir: &Path) -> bool {
    if ready_path.as_os_str().is_empty() || ready_dir.as_os_str().is_empty() {
        return false;
    }
    if ready_path
        .components()
        .any(|component| matches!(component, std::path::Component::ParentDir))
    {
        return false;
    }
    let Some(parent) = ready_path.parent() else {
        return false;
    };
    normalize_path(parent) == normalize_path(ready_dir)
}

fn main() {
    let ready_path = std::env::var_os(UPDATE_READY_ENV)
        .map(PathBuf::from)
        .expect("update helper did not provide a readiness marker");
    let ready_dir = std::env::var_os(UPDATE_TEST_READY_DIR_ENV)
        .map(PathBuf::from)
        .expect("update helper did not provide a readiness directory");
    assert!(
        ready_path_is_allowed(&ready_path, &ready_dir),
        "update readiness marker is outside the allowed ready directory"
    );

    let current_exe = std::env::current_exe().expect("vNext fixture has no executable path");
    let work_dir = current_exe
        .parent()
        .expect("vNext fixture has no working directory");

    atomic_file::write_atomic(
        &work_dir.join("vnext.pid"),
        std::process::id().to_string().as_bytes(),
    )
    .expect("vNext fixture could not publish its PID");
    atomic_file::write_atomic(
        &work_dir.join("vnext-ready-path.txt"),
        ready_path.to_string_lossy().as_bytes(),
    )
    .expect("vNext fixture could not record the ready path");
    atomic_file::write_atomic(&ready_path, UPDATE_READY_CONTENT)
        .expect("vNext fixture could not signal update readiness");

    // Stay alive long enough for the helper and the test to verify hand-off.
    thread::sleep(Duration::from_secs(30));
}
