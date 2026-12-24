mod atomic_file;

fn main() {
    let current_exe = std::env::current_exe().expect("vNext fail fixture has no executable path");
    let work_dir = current_exe
        .parent()
        .expect("vNext fail fixture has no working directory");
    atomic_file::write_atomic(&work_dir.join("vnext-entered.marker"), b"entered\n")
        .expect("vNext fail fixture could not publish the entered marker");

    // Deliberately exit before writing GENGCHOU_UPDATE_READY_FILE. The helper must
    // treat this as a failed startup and restore the previous executable.
    std::process::exit(23);
}
