use std::io;
use std::process::{Child, ChildStdin, ChildStdout, Command, ExitStatus, Stdio};

use crate::HelperSpec;

#[cfg(windows)]
mod win_job {
    use std::io;
    use std::os::windows::io::AsRawHandle;
    use std::process::Child;

    use windows::Win32::Foundation::{CloseHandle, HANDLE};
    use windows::Win32::System::JobObjects::{
        AssignProcessToJobObject, CreateJobObjectW, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JobObjectExtendedLimitInformation,
        SetInformationJobObject, TerminateJobObject,
    };
    use windows::core::PCWSTR;

    pub struct JobGuard(HANDLE);

    // SAFETY: Win32 job object handles are kernel handles that can be transferred between
    // threads and closed from any thread.
    unsafe impl Send for JobGuard {}

    impl JobGuard {
        pub fn create() -> io::Result<Self> {
            // SAFETY: Creating an unnamed job object with null security attributes and name
            // has no pointer preconditions.
            let handle = unsafe { CreateJobObjectW(None, PCWSTR::null()) }
                .map_err(|e| io::Error::other(format!("CreateJobObjectW failed: {e}")))?;
            let guard = Self(handle);

            let mut limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
            limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            // SAFETY: `guard.0` is a valid job object handle and `&limits` points to an
            // initialized `JOBOBJECT_EXTENDED_LIMIT_INFORMATION` of the stated byte size.
            unsafe {
                SetInformationJobObject(
                    guard.0,
                    JobObjectExtendedLimitInformation,
                    (&limits as *const JOBOBJECT_EXTENDED_LIMIT_INFORMATION).cast(),
                    std::mem::size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
                )
            }
            .map_err(|e| io::Error::other(format!("SetInformationJobObject failed: {e}")))?;

            Ok(guard)
        }

        pub fn assign(&self, child: &Child) -> io::Result<()> {
            let proc_handle = HANDLE(child.as_raw_handle());
            // SAFETY: `self.0` is a valid job object handle and `proc_handle` is the live
            // process handle owned by `child`.
            unsafe { AssignProcessToJobObject(self.0, proc_handle) }
                .map_err(|e| io::Error::other(format!("AssignProcessToJobObject failed: {e}")))
        }

        pub fn terminate(&self) {
            // SAFETY: `self.0` is a valid job object handle owned exclusively by `self`.
            let _ = unsafe { TerminateJobObject(self.0, 1) };
        }
    }

    impl Drop for JobGuard {
        fn drop(&mut self) {
            // SAFETY: `self.0` is a valid handle owned solely by `self` and closed once here.
            let _ = unsafe { CloseHandle(self.0) };
        }
    }
}

pub struct SpawnedChild {
    child: Child,
    #[cfg(windows)]
    job: win_job::JobGuard,
}

impl SpawnedChild {
    pub fn spawn(spec: &HelperSpec) -> io::Result<(Self, ChildStdin, ChildStdout)> {
        if !spec.program.is_absolute() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "helper program path must be absolute",
            ));
        }

        #[cfg(windows)]
        let job = win_job::JobGuard::create()?;

        let mut cmd = Command::new(&spec.program);
        cmd.args(&spec.args)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());

        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            use windows::Win32::System::Threading::CREATE_NO_WINDOW;
            cmd.creation_flags(CREATE_NO_WINDOW.0);
        }

        let mut child = cmd.spawn()?;

        #[cfg(windows)]
        if let Err(e) = job.assign(&child) {
            let _ = child.kill();
            let _ = child.wait();
            return Err(e);
        }

        let stdin = child
            .stdin
            .take()
            .ok_or_else(|| io::Error::other("helper stdin pipe unavailable"))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| io::Error::other("helper stdout pipe unavailable"))?;

        Ok((
            Self {
                child,
                #[cfg(windows)]
                job,
            },
            stdin,
            stdout,
        ))
    }

    pub fn pid(&self) -> u32 {
        self.child.id()
    }

    pub fn kill(&mut self) {
        #[cfg(windows)]
        self.job.terminate();
        let _ = self.child.kill();
    }

    pub fn try_wait(&mut self) -> io::Result<Option<ExitStatus>> {
        self.child.try_wait()
    }

    pub fn wait(&mut self) -> io::Result<ExitStatus> {
        self.child.wait()
    }
}
