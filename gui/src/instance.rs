//! 跨平台单实例保护与窗口唤醒（零第三方依赖，macOS / Windows / Linux 通用）。
//! 原理：主实例绑定 127.0.0.1 随机端口并将 `<port> <token>` 写入 `instance.lock`；
//! 重复启动时尝试握手 `WAKE <token>`，若主实例回应 `OK` 则唤醒主窗口并退出新进程。
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::PathBuf;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};
use std::thread;
use std::time::Duration;

pub enum SingleInstance {
    Primary(InstanceGuard),
    AlreadyRunning,
}

pub struct InstanceGuard {
    lock_path: PathBuf,
    wake_flag: Arc<AtomicBool>,
    stop_flag: Arc<AtomicBool>,
    port: u16,
}

impl InstanceGuard {
    pub fn take_wake_request(&self) -> bool {
        self.wake_flag.swap(false, Ordering::AcqRel)
    }

    #[cfg(test)]
    pub fn port(&self) -> u16 {
        self.port
    }
}

impl Drop for InstanceGuard {
    fn drop(&mut self) {
        self.stop_flag.store(true, Ordering::Release);
        // Unblock accept loop cleanly
        let _ = TcpStream::connect_timeout(
            &SocketAddr::from(([127, 0, 0, 1], self.port)),
            Duration::from_millis(60),
        );
        let _ = fs::remove_file(&self.lock_path);
    }
}

pub fn acquire(lock_dir: PathBuf) -> SingleInstance {
    let _ = fs::create_dir_all(&lock_dir);
    let lock_path = lock_dir.join("instance.lock");

    // 1. Check if an existing primary instance is alive
    if let Ok(content) = fs::read_to_string(&lock_path) {
        let mut parts = content.split_whitespace();
        if let (Some(port_str), Some(token)) = (parts.next(), parts.next()) {
            if let Ok(port) = port_str.parse::<u16>() {
                if try_wake_existing(port, token) {
                    return SingleInstance::AlreadyRunning;
                }
            }
        }
    }

    // 2. Become primary instance
    let listener = match TcpListener::bind(("127.0.0.1", 0)) {
        Ok(l) => l,
        Err(_) => {
            // Even if loopback bind fails in a restricted sandbox, allow running
            return SingleInstance::Primary(InstanceGuard {
                lock_path,
                wake_flag: Arc::new(AtomicBool::new(false)),
                stop_flag: Arc::new(AtomicBool::new(false)),
                port: 0,
            });
        }
    };
    let port = listener.local_addr().map(|a| a.port()).unwrap_or(0);
    let token = generate_token();
    let _ = fs::write(&lock_path, format!("{port} {token}\n"));

    let wake_flag = Arc::new(AtomicBool::new(false));
    let stop_flag = Arc::new(AtomicBool::new(false));
    let wake_clone = wake_flag.clone();
    let stop_clone = stop_flag.clone();

    thread::spawn(move || {
        for stream in listener.incoming() {
            if stop_clone.load(Ordering::Acquire) {
                break;
            }
            let Ok(mut stream) = stream else {
                continue;
            };
            let _ = stream.set_read_timeout(Some(Duration::from_millis(300)));
            let _ = stream.set_write_timeout(Some(Duration::from_millis(300)));
            let mut line = String::new();
            let mut reader = BufReader::new(&stream);
            if reader.read_line(&mut line).is_ok() {
                if line.trim() == format!("WAKE {token}") {
                    wake_clone.store(true, Ordering::Release);
                    let _ = stream.write_all(b"OK\n");
                }
            }
        }
    });

    SingleInstance::Primary(InstanceGuard {
        lock_path,
        wake_flag,
        stop_flag,
        port,
    })
}

fn try_wake_existing(port: u16, token: &str) -> bool {
    let addr = SocketAddr::from(([127, 0, 0, 1], port));
    let Ok(mut stream) = TcpStream::connect_timeout(&addr, Duration::from_millis(220)) else {
        return false;
    };
    let _ = stream.set_read_timeout(Some(Duration::from_millis(300)));
    let _ = stream.set_write_timeout(Some(Duration::from_millis(300)));
    if stream
        .write_all(format!("WAKE {token}\n").as_bytes())
        .is_err()
    {
        return false;
    }
    let mut resp = String::new();
    let mut reader = BufReader::new(&stream);
    reader.read_line(&mut resp).is_ok() && resp.trim() == "OK"
}

fn generate_token() -> String {
    use std::collections::hash_map::RandomState;
    use std::hash::{BuildHasher, Hasher};
    let mut h = RandomState::new().build_hasher();
    h.write_u32(std::process::id());
    format!("{:016x}", h.finish())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn single_instance_wakes_primary() {
        let dir = std::env::temp_dir().join(format!("ckck-inst-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);

        let guard = match acquire(dir.clone()) {
            SingleInstance::Primary(g) => g,
            SingleInstance::AlreadyRunning => panic!("first instance must be primary"),
        };
        assert!(guard.port() > 0);
        assert!(!guard.take_wake_request());

        match acquire(dir.clone()) {
            SingleInstance::AlreadyRunning => {}
            SingleInstance::Primary(_) => panic!("second instance should detect primary"),
        }

        // Wait briefly for acceptor thread to flip wake_flag
        thread::sleep(Duration::from_millis(40));
        assert!(guard.take_wake_request());
        assert!(!guard.take_wake_request());

        drop(guard);
        let _ = fs::remove_dir_all(&dir);
    }
}
