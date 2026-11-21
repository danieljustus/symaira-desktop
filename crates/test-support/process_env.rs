//! Hermetic process environments for the Go-recorded replay tests.
use std::process::Command;

pub trait IsolatedEnvironment {
    fn isolated_env(&mut self) -> &mut Self;
}

impl IsolatedEnvironment for Command {
    fn isolated_env(&mut self) -> &mut Self {
        self.env_clear();
        // RUST-018: the automatic pre-Rust state backup is covered by its own
        // tests; every other hermetic process opts out so the Go-recorded
        // side-effect fixtures (exact file trees) stay unchanged.
        self.env("SYMDESK_PRE_RUST_BACKUP", "off");
        // The memory backend defaults to `auto` (plan P4), which would use a
        // Brain memory database found under the test's HOME or XDG roots.
        // Every frozen replay is recorded against the `symmemory` process
        // path, so hermetic processes pin it; tests of the selection itself
        // set `SYMDESK_MEMORY` after `isolated_env`.
        self.env("SYMDESK_MEMORY", "process");
        // A coverage run (`cargo llvm-cov`) starts instrumented binaries that
        // write a profile on exit. Without the variable it lands as
        // `default_*.profraw` in the working directory the test observes.
        // The child profile is discarded: forwarding the parent's pattern
        // keeps one file of several megabytes per child process (more than
        // 150 GB in one workspace run).
        if std::env::var_os("LLVM_PROFILE_FILE").is_some() {
            self.env("LLVM_PROFILE_FILE", "/dev/null");
        }
        self
    }
}
