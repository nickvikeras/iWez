//! Measured (not estimated) CPU and memory of the core, via Mach / libproc (Apple targets only).

use parking_lot::Mutex;

/// Mach thread ports of the live threads of the core's tokio runtime (workers + blocking).
static CORE_THREADS: Mutex<Vec<libc::mach_port_t>> = Mutex::new(Vec::new());

extern "C" {
    fn mach_port_deallocate(
        task: libc::mach_port_t,
        name: libc::mach_port_t,
    ) -> libc::kern_return_t;
}

/// Runtime `on_thread_start` hook: keeps the send right `mach_thread_self()` returns.
pub fn register_current_thread() {
    #[allow(deprecated)]
    let port = unsafe { libc::mach_thread_self() };
    CORE_THREADS.lock().push(port);
}

/// Runtime `on_thread_stop` hook: forgets the thread and releases both send rights (the one
/// kept at start and the one this call's `mach_thread_self()` adds; a thread's port name is the
/// same for every call).
pub fn unregister_current_thread() {
    #[allow(deprecated)]
    let port = unsafe { libc::mach_thread_self() };
    let mut threads = CORE_THREADS.lock();
    #[allow(deprecated)]
    let task = unsafe { libc::mach_task_self() };
    if let Some(i) = threads.iter().position(|&t| t == port) {
        threads.swap_remove(i);
        unsafe { mach_port_deallocate(task, port) };
    }
    unsafe { mach_port_deallocate(task, port) };
}

/// (user+system CPU seconds summed over live core threads, number of live threads).
/// Threads that already exited (blocking pool) drop out of the sum.
pub fn core_threads_cpu() -> (f64, u32) {
    let threads = CORE_THREADS.lock();
    let mut total = 0.0;
    let mut live = 0;
    for &t in threads.iter() {
        let mut info: libc::thread_basic_info = unsafe { std::mem::zeroed() };
        let mut count = libc::THREAD_BASIC_INFO_COUNT;
        let kr = unsafe {
            #[allow(deprecated)]
            libc::thread_info(
                t,
                libc::THREAD_BASIC_INFO as libc::thread_flavor_t,
                &mut info as *mut _ as libc::thread_info_t,
                &mut count,
            )
        };
        if kr != 0 {
            continue;
        }
        live += 1;
        let tv = |t: libc::time_value_t| t.seconds as f64 + t.microseconds as f64 / 1e6;
        total += tv(info.user_time) + tv(info.system_time);
    }
    (total, live)
}

/// CPU seconds (user+system) of the whole process.
pub fn process_cpu() -> f64 {
    let mut ru: libc::rusage = unsafe { std::mem::zeroed() };
    unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut ru) };
    let tv = |t: libc::timeval| t.tv_sec as f64 + t.tv_usec as f64 / 1e6;
    tv(ru.ru_utime) + tv(ru.ru_stime)
}

/// (phys_footprint, resident_size) in bytes: phys_footprint is what Xcode and jetsam count.
pub fn memory() -> (u64, u64) {
    let mut ri: libc::rusage_info_v4 = unsafe { std::mem::zeroed() };
    let rc = unsafe {
        libc::proc_pid_rusage(
            libc::getpid(),
            libc::RUSAGE_INFO_V4,
            &mut ri as *mut _ as *mut libc::rusage_info_t,
        )
    };
    if rc != 0 {
        return (0, 0);
    }
    (ri.ri_phys_footprint, ri.ri_resident_size)
}
