use std::fs::{self, OpenOptions};
use std::io::{self, Read, Write};
use std::net::TcpListener;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::thread;

pub const DEFAULT_CONTROL_BIND: &str = concat!("[::]:", env!("IDS_CONTROL_PORT"));
pub const DEFAULT_BACKLIGHT_ROOT: &str = "/sys/class/backlight/acpi_video0";
pub const BACKLIGHT_CLASS_ROOT: &str = "/sys/class/backlight";

// The Mac sender builds its messages from the same definitions in
// IDisplayWire.h; build.rs reads them from that file.
const MESSAGE_MAGIC: &[u8; 8] = wire_magic(env!("IDS_BRIGHTNESS_STEP_MAGIC"));
const MESSAGE_SET_MAGIC: &[u8; 8] = wire_magic(env!("IDS_BRIGHTNESS_SET_MAGIC"));
const MESSAGE_QUERY_MAGIC: &[u8; 8] = wire_magic(env!("IDS_BRIGHTNESS_QUERY_MAGIC"));
const MESSAGE_SIZE: usize = wire_size(env!("IDS_CONTROL_MESSAGE_SIZE"));
const RESPONSE_MAGIC: &[u8; 8] = wire_magic(env!("IDS_BRIGHTNESS_VALUE_MAGIC"));
const VOLUME_SET_MAGIC: &[u8; 8] = wire_magic(env!("IDS_VOLUME_SET_MAGIC"));
const VOLUME_RESPONSE_MAGIC: &[u8; 8] = wire_magic(env!("IDS_VOLUME_VALUE_MAGIC"));
const MUTE_SET_MAGIC: &[u8; 8] = wire_magic(env!("IDS_MUTE_SET_MAGIC"));
const MUTE_RESPONSE_MAGIC: &[u8; 8] = wire_magic(env!("IDS_MUTE_VALUE_MAGIC"));
const NIGHT_SET_MAGIC: &[u8; 8] = wire_magic(env!("IDS_NIGHT_SET_MAGIC"));
const NIGHT_QUERY_MAGIC: &[u8; 8] = wire_magic(env!("IDS_NIGHT_QUERY_MAGIC"));
const NIGHT_RESPONSE_MAGIC: &[u8; 8] = wire_magic(env!("IDS_NIGHT_VALUE_MAGIC"));
const WORKER_NIGHT_OFF: u8 = wire_byte(env!("IDS_WORKER_NIGHT_OFF"));
const WORKER_NIGHT_ON: u8 = wire_byte(env!("IDS_WORKER_NIGHT_ON"));

/// A decimal byte from the wire header, at compile time.
const fn wire_byte(text: &str) -> u8 {
    let bytes = text.as_bytes();
    let mut value: u32 = 0;
    let mut index = 0;
    while index < bytes.len() {
        assert!(bytes[index].is_ascii_digit(), "a wire byte is decimal");
        value = value * 10 + (bytes[index] - b'0') as u32;
        index += 1;
    }
    assert!(value <= 255, "a wire byte fits in a u8");
    value as u8
}

const fn wire_size(text: &str) -> usize {
    let digits = text.as_bytes();
    let mut size = 0;
    let mut index = 0;
    while index < digits.len() {
        assert!(digits[index].is_ascii_digit(), "a wire size is a number");
        size = size * 10 + (digits[index] - b'0') as usize;
        index += 1;
    }
    size
}

const fn wire_magic(text: &'static str) -> &'static [u8; 8] {
    match text.as_bytes().first_chunk::<8>() {
        Some(magic) if text.len() == 8 => magic,
        _ => panic!("a wire magic is eight bytes"),
    }
}
const RESPONSE_SIZE: usize = MESSAGE_SIZE;
const COMMAND_BRIGHTNESS_DOWN: u8 = 1;
const COMMAND_BRIGHTNESS_UP: u8 = 2;
const COMMAND_BRIGHTNESS_FINE_DOWN: u8 = 3;
const COMMAND_BRIGHTNESS_FINE_UP: u8 = 4;
pub const BRIGHTNESS_FINE_STEPS: u32 = 64;
const BRIGHTNESS_COARSE_UNITS: u32 = 4;

// 13/64 = 20.3125%. The first native fine step above 20% is the crossover:
// unit 13 uses the panel's minimum physical backlight with unity shader output;
// units 0...12 keep that physical floor and dim in the Radeon GLES renderer.
pub const SOFTWARE_DIM_FLOOR_UNIT: u32 = 13;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum BrightnessStep {
    Down,
    Up,
    FineDown,
    FineUp,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum ControlRequest {
    BrightnessStep(BrightnessStep),
    SetBrightnessFineUnit(u32),
    QueryBrightness,
    SetVolumeUnit(u8),
    SetMute(bool),
    SetNight(bool),
    QueryNight,
}

/// What the panel shows besides the picture: brightness as one unit in
/// 0...64, and whether Night Shift warms the picture.
///
/// Three things have to agree on the brightness: the sysfs backlight, the unit
/// this process remembers, and the byte the video worker reads to dim the
/// picture below the backlight's floor. A change holds one lock across all
/// three, so two clients stepping at once cannot leave the backlight and the
/// worker on different units. Night Shift lives only in the worker, which
/// gets it on the same pipe.
pub struct Brightness {
    backlight_root: PathBuf,
    max_brightness: u32,
    unit: Mutex<PanelState>,
    worker_read: OwnedFd,
    worker_write: OwnedFd,
}

#[derive(Clone, Copy)]
struct PanelState {
    unit: u8,
    night: bool,
}

fn night_byte(night: bool) -> u8 {
    if night {
        WORKER_NIGHT_ON
    } else {
        WORKER_NIGHT_OFF
    }
}

impl Brightness {
    /// Reads the backlight and queues its unit for the first video worker.
    pub fn open(backlight_root: &Path) -> io::Result<Self> {
        let max_brightness = read_value(&backlight_root.join("max_brightness"))?;
        if max_brightness == 0 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "backlight max_brightness must be greater than zero",
            ));
        }
        let raw_brightness = read_value(&backlight_root.join("brightness"))?;
        if raw_brightness > max_brightness {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!(
                    "current brightness {raw_brightness} exceeds max_brightness {max_brightness}"
                ),
            ));
        }

        let unit = raw_to_logical_unit(raw_brightness, max_brightness) as u8;
        let (worker_read, worker_write) = nonblocking_pipe()?;
        publish_output(worker_write.as_raw_fd(), unit)?;

        println!(
            "idisplayd: brightness_backend={} logical={}/{} physical={}/{} software_floor={}/{}",
            backlight_root.display(),
            unit,
            BRIGHTNESS_FINE_STEPS,
            raw_brightness,
            max_brightness,
            SOFTWARE_DIM_FLOOR_UNIT,
            BRIGHTNESS_FINE_STEPS
        );

        Ok(Self {
            backlight_root: backlight_root.to_path_buf(),
            max_brightness,
            unit: Mutex::new(PanelState { unit, night: false }),
            worker_read,
            worker_write,
        })
    }

    /// The read end the video worker inherits: one byte per brightness change.
    pub fn worker_fd(&self) -> RawFd {
        self.worker_read.as_raw_fd()
    }

    /// Call before starting a video worker. Bytes queued for a worker that has
    /// exited are discarded, and the new one finds exactly the current unit
    /// and Night Shift.
    pub fn reseed_worker(&self) -> io::Result<()> {
        let state = self.lock()?;

        let mut buffer = [0_u8; 256];
        loop {
            let read = unsafe {
                libc::read(
                    self.worker_read.as_raw_fd(),
                    buffer.as_mut_ptr().cast(),
                    buffer.len(),
                )
            };
            if read > 0 {
                continue;
            }
            if read == 0 {
                break;
            }
            let error = io::Error::last_os_error();
            if error.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            if error.kind() == io::ErrorKind::WouldBlock {
                break;
            }
            return Err(error);
        }

        publish_output(self.worker_write.as_raw_fd(), state.unit)?;
        if state.night {
            publish_output(self.worker_write.as_raw_fd(), night_byte(true))?;
        }
        Ok(())
    }

    fn current(&self) -> io::Result<u8> {
        Ok(self.lock()?.unit)
    }

    fn night(&self) -> io::Result<bool> {
        Ok(self.lock()?.night)
    }

    fn set_night(&self, night: bool) -> io::Result<bool> {
        let mut state = self.lock()?;
        state.night = night;
        publish_output(self.worker_write.as_raw_fd(), night_byte(night))?;
        Ok(night)
    }

    fn set(&self, unit: u32) -> io::Result<u8> {
        self.change(|_| unit)
    }

    fn step(&self, step: BrightnessStep) -> io::Result<u8> {
        self.change(|unit| stepped_logical_brightness(unit, step))
    }

    /// Backlight first: a unit the backlight refused is neither remembered nor
    /// sent to the worker.
    fn change(&self, target: impl FnOnce(u32) -> u32) -> io::Result<u8> {
        let mut state = self.lock()?;
        let old_unit = u32::from(state.unit);
        let target_unit = target(old_unit);
        apply_unit(
            &self.backlight_root,
            self.max_brightness,
            old_unit,
            target_unit,
        )?;
        state.unit = target_unit as u8;
        publish_output(self.worker_write.as_raw_fd(), target_unit as u8)?;
        Ok(target_unit as u8)
    }

    fn lock(&self) -> io::Result<std::sync::MutexGuard<'_, PanelState>> {
        self.unit
            .lock()
            .map_err(|_| io::Error::other("brightness state lock poisoned"))
    }
}

/// Serves brightness, volume and mute requests on `bind` from a background
/// thread, one more thread per client, for the life of the process.
pub fn start_server(bind: &str, brightness: Arc<Brightness>) -> io::Result<()> {
    let listener = TcpListener::bind(bind)?;
    println!("idisplayd: control listening on {bind}");
    thread::Builder::new()
        .name("idisplay-control".to_string())
        .spawn(move || serve(listener, brightness))?;
    Ok(())
}

fn serve(listener: TcpListener, brightness: Arc<Brightness>) {
    for incoming in listener.incoming() {
        match incoming {
            Ok(mut stream) => {
                let brightness = Arc::clone(&brightness);
                if let Err(error) = thread::Builder::new()
                    .name("idisplay-control-client".to_string())
                    .spawn(move || {
                        let result = stream.peer_addr().and_then(|peer| {
                            println!("idisplayd: control client connected from {peer}");
                            handle_client(&mut stream, &brightness)
                        });
                        if let Err(error) = result {
                            eprintln!("idisplayd: control client ended with error: {error}");
                        }
                    })
                {
                    eprintln!("idisplayd: control client thread failed: {error}");
                }
            }
            Err(error) => {
                eprintln!("idisplayd: control accept failed: {error}");
            }
        }
    }
}

/// Answers requests until the client hangs up. A malformed request, or one the
/// backlight or the mixer refuses, ends the client with that error.
fn handle_client(stream: &mut (impl Read + Write), brightness: &Brightness) -> io::Result<()> {
    loop {
        let mut message = [0_u8; MESSAGE_SIZE];
        match stream.read_exact(&mut message) {
            Ok(()) => {}
            Err(error) if error.kind() == io::ErrorKind::UnexpectedEof => {
                return Ok(());
            }
            Err(error) => return Err(error),
        }

        match parse_message(&message)? {
            ControlRequest::BrightnessStep(step) => {
                let unit = brightness.step(step)?;
                write_response(stream, RESPONSE_MAGIC, unit)?;
            }
            ControlRequest::SetBrightnessFineUnit(unit) => {
                let unit = brightness.set(unit)?;
                write_response(stream, RESPONSE_MAGIC, unit)?;
            }
            ControlRequest::QueryBrightness => {
                write_response(stream, RESPONSE_MAGIC, brightness.current()?)?;
            }
            ControlRequest::SetVolumeUnit(unit) => {
                apply_volume_unit(unit)?;
                write_response(stream, VOLUME_RESPONSE_MAGIC, unit)?;
            }
            ControlRequest::SetMute(muted) => {
                apply_mute(muted)?;
                write_response(stream, MUTE_RESPONSE_MAGIC, u8::from(muted))?;
            }
            ControlRequest::SetNight(night) => {
                let night = brightness.set_night(night)?;
                write_response(stream, NIGHT_RESPONSE_MAGIC, u8::from(night))?;
            }
            ControlRequest::QueryNight => {
                write_response(stream, NIGHT_RESPONSE_MAGIC, u8::from(brightness.night()?))?;
            }
        }
    }
}

fn parse_message(message: &[u8; MESSAGE_SIZE]) -> io::Result<ControlRequest> {
    if &message[..MESSAGE_MAGIC.len()] == MESSAGE_MAGIC {
        let step = match message[MESSAGE_MAGIC.len()] {
            COMMAND_BRIGHTNESS_DOWN => BrightnessStep::Down,
            COMMAND_BRIGHTNESS_UP => BrightnessStep::Up,
            COMMAND_BRIGHTNESS_FINE_DOWN => BrightnessStep::FineDown,
            COMMAND_BRIGHTNESS_FINE_UP => BrightnessStep::FineUp,
            command => {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("unknown brightness command {command}"),
                ))
            }
        };
        return Ok(ControlRequest::BrightnessStep(step));
    }

    if &message[..MESSAGE_SET_MAGIC.len()] == MESSAGE_SET_MAGIC {
        let fine_unit = u32::from(message[MESSAGE_SET_MAGIC.len()]);
        if fine_unit > BRIGHTNESS_FINE_STEPS {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("brightness fine unit {fine_unit} exceeds {BRIGHTNESS_FINE_STEPS}"),
            ));
        }
        return Ok(ControlRequest::SetBrightnessFineUnit(fine_unit));
    }

    if &message[..MESSAGE_QUERY_MAGIC.len()] == MESSAGE_QUERY_MAGIC {
        return Ok(ControlRequest::QueryBrightness);
    }

    if &message[..VOLUME_SET_MAGIC.len()] == VOLUME_SET_MAGIC {
        return Ok(ControlRequest::SetVolumeUnit(
            message[VOLUME_SET_MAGIC.len()],
        ));
    }

    if &message[..MUTE_SET_MAGIC.len()] == MUTE_SET_MAGIC {
        let muted = match message[MUTE_SET_MAGIC.len()] {
            0 => false,
            1 => true,
            value => {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("invalid mute value {value}"),
                ))
            }
        };
        return Ok(ControlRequest::SetMute(muted));
    }

    if &message[..NIGHT_SET_MAGIC.len()] == NIGHT_SET_MAGIC {
        let night = match message[NIGHT_SET_MAGIC.len()] {
            0 => false,
            1 => true,
            value => {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("invalid night shift value {value}"),
                ))
            }
        };
        return Ok(ControlRequest::SetNight(night));
    }

    if &message[..NIGHT_QUERY_MAGIC.len()] == NIGHT_QUERY_MAGIC {
        return Ok(ControlRequest::QueryNight);
    }

    Err(io::Error::new(
        io::ErrorKind::InvalidData,
        "invalid iDisplay control magic/version",
    ))
}

fn apply_unit(
    backlight_root: &Path,
    max_brightness: u32,
    old_unit: u32,
    target_unit: u32,
) -> io::Result<()> {
    if target_unit > BRIGHTNESS_FINE_STEPS {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("brightness fine unit {target_unit} exceeds {BRIGHTNESS_FINE_STEPS}"),
        ));
    }

    let brightness_path = backlight_root.join("brightness");
    let current_raw = read_value(&brightness_path)?;
    if current_raw > max_brightness {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("current brightness {current_raw} exceeds max_brightness {max_brightness}"),
        ));
    }

    let target_raw = logical_unit_to_raw(target_unit, max_brightness);
    if target_raw != current_raw {
        write_value(&brightness_path, target_raw)?;
    }

    let software_scale = software_scale_for_unit(target_unit);
    println!(
        "idisplayd: brightness logical {old_unit} -> {target_unit}/{} physical {current_raw} -> {target_raw}/{max_brightness} software_scale={software_scale:.4}",
        BRIGHTNESS_FINE_STEPS
    );
    Ok(())
}

fn stepped_logical_brightness(current_unit: u32, step: BrightnessStep) -> u32 {
    let delta = match step {
        BrightnessStep::Down | BrightnessStep::Up => BRIGHTNESS_COARSE_UNITS,
        BrightnessStep::FineDown | BrightnessStep::FineUp => 1,
    };

    match step {
        BrightnessStep::Down | BrightnessStep::FineDown => current_unit.saturating_sub(delta),
        BrightnessStep::Up | BrightnessStep::FineUp => current_unit
            .saturating_add(delta)
            .min(BRIGHTNESS_FINE_STEPS),
    }
}

fn raw_to_logical_unit(raw: u32, max_brightness: u32) -> u32 {
    if raw == 0 {
        return SOFTWARE_DIM_FLOOR_UNIT;
    }

    let physical_units = BRIGHTNESS_FINE_STEPS - SOFTWARE_DIM_FLOOR_UNIT;
    SOFTWARE_DIM_FLOOR_UNIT
        + ((u64::from(raw) * u64::from(physical_units) + u64::from(max_brightness) / 2)
            / u64::from(max_brightness)) as u32
}

fn logical_unit_to_raw(unit: u32, max_brightness: u32) -> u32 {
    if unit <= SOFTWARE_DIM_FLOOR_UNIT {
        return 0;
    }

    let physical_units = BRIGHTNESS_FINE_STEPS - SOFTWARE_DIM_FLOOR_UNIT;
    ((u64::from(unit - SOFTWARE_DIM_FLOOR_UNIT) * u64::from(max_brightness)
        + u64::from(physical_units) / 2)
        / u64::from(physical_units)) as u32
}

fn software_scale_for_unit(unit: u32) -> f64 {
    if unit >= SOFTWARE_DIM_FLOOR_UNIT {
        1.0
    } else {
        f64::from(unit) / f64::from(SOFTWARE_DIM_FLOOR_UNIT)
    }
}

fn publish_output(fd: RawFd, fine_unit: u8) -> io::Result<()> {
    let byte = [fine_unit];
    let written = unsafe { libc::write(fd, byte.as_ptr().cast(), byte.len()) };
    if written == 1 {
        return Ok(());
    }
    if written < 0 {
        let error = io::Error::last_os_error();
        if matches!(
            error.kind(),
            io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
        ) {
            return Ok(());
        }
        return Err(error);
    }

    Err(io::Error::new(
        io::ErrorKind::WriteZero,
        "brightness output pipe short write",
    ))
}

/// A close-on-exec, non-blocking pipe: (read end, write end).
fn nonblocking_pipe() -> io::Result<(OwnedFd, OwnedFd)> {
    let mut fds = [-1_i32; 2];
    #[cfg(target_os = "linux")]
    let result = unsafe { libc::pipe2(fds.as_mut_ptr(), libc::O_CLOEXEC | libc::O_NONBLOCK) };
    #[cfg(not(target_os = "linux"))]
    let result = unsafe { libc::pipe(fds.as_mut_ptr()) };
    if result != 0 {
        return Err(io::Error::last_os_error());
    }
    let ends = unsafe { (OwnedFd::from_raw_fd(fds[0]), OwnedFd::from_raw_fd(fds[1])) };

    // pipe2 is Linux-only. Hosts that only run the tests set the flags after.
    #[cfg(not(target_os = "linux"))]
    for fd in fds {
        let set = unsafe {
            libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) == 0
                && libc::fcntl(fd, libc::F_SETFL, libc::O_NONBLOCK) == 0
        };
        if !set {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(ends)
}

fn write_response(stream: &mut impl Write, magic: &[u8; 8], value: u8) -> io::Result<()> {
    let mut response = [0_u8; RESPONSE_SIZE];
    response[..magic.len()].copy_from_slice(magic);
    response[magic.len()] = value;
    stream.write_all(&response)
}

fn apply_volume_unit(unit: u8) -> io::Result<()> {
    let scalar = volume_scalar(unit);
    run_wpctl(&["set-volume", "@DEFAULT_AUDIO_SINK@", scalar.as_str()])?;
    println!("idisplayd: speaker volume {unit}/255 ({scalar})");
    Ok(())
}

fn apply_mute(muted: bool) -> io::Result<()> {
    let value = if muted { "1" } else { "0" };
    run_wpctl(&["set-mute", "@DEFAULT_AUDIO_SINK@", value])?;
    println!("idisplayd: speaker mute={muted}");
    Ok(())
}

fn volume_scalar(unit: u8) -> String {
    format!("{:.6}", f64::from(unit) / 255.0)
}

fn run_wpctl(args: &[&str]) -> io::Result<()> {
    let output = Command::new("wpctl").args(args).output()?;
    if output.status.success() {
        return Ok(());
    }

    let stderr = String::from_utf8_lossy(&output.stderr);
    Err(io::Error::other(format!(
        "wpctl {} failed with {}: {}",
        args.join(" "),
        output.status,
        stderr.trim()
    )))
}

/// The backlight the control server drives.
///
/// The iMac18,3 exposes the panel as `acpi_video0`, which stays the default.
/// Another iMac (the iMac19,1, or a firmware that enumerates ACPI video
/// differently) can name it otherwise, and a missing default would otherwise
/// stop idisplayd before video starts. So when the default path has no
/// `max_brightness`, pick the best candidate in the backlight class: any
/// `acpi_video*` first, then the firmware, platform and raw kernel types.
/// An explicit `--backlight-root` other than the default is always kept.
pub fn resolve_backlight_root(requested: &Path, class_root: &Path) -> PathBuf {
    if requested != Path::new(DEFAULT_BACKLIGHT_ROOT) || requested.join("max_brightness").is_file()
    {
        return requested.to_path_buf();
    }

    let Ok(entries) = fs::read_dir(class_root) else {
        return requested.to_path_buf();
    };
    let mut candidates: Vec<(u8, String, PathBuf)> = entries
        .filter_map(Result::ok)
        .filter_map(|entry| {
            let name = entry.file_name().to_str()?.to_string();
            let path = class_root.join(&name);
            if !path.join("max_brightness").is_file() {
                return None;
            }
            let kind = fs::read_to_string(path.join("type")).unwrap_or_default();
            let rank = if name.starts_with("acpi_video") {
                0
            } else {
                match kind.trim() {
                    "firmware" => 1,
                    "platform" => 2,
                    "raw" => 3,
                    _ => 4,
                }
            };
            Some((rank, name, path))
        })
        .collect();
    candidates.sort();
    candidates
        .into_iter()
        .next()
        .map_or_else(|| requested.to_path_buf(), |(_, _, path)| path)
}

fn read_value(path: &Path) -> io::Result<u32> {
    let value = fs::read_to_string(path)?;
    value.trim().parse::<u32>().map_err(|error| {
        io::Error::new(
            io::ErrorKind::InvalidData,
            format!("invalid integer in {}: {error}", path.display()),
        )
    })
}

fn write_value(path: &Path, value: u32) -> io::Result<()> {
    let mut file = OpenOptions::new().write(true).open(path)?;
    write_sysfs_value(&mut file, value).map_err(|error| {
        io::Error::new(
            error.kind(),
            format!("write {} failed: {error}", path.display()),
        )
    })
}

fn write_sysfs_value(writer: &mut impl Write, value: u32) -> io::Result<()> {
    let text = value.to_string();
    let written = writer.write(text.as_bytes())?;
    if written != text.len() {
        return Err(io::Error::new(
            io::ErrorKind::WriteZero,
            format!("short sysfs write: wrote {written} of {} bytes", text.len()),
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    struct BacklightClass(PathBuf);

    impl BacklightClass {
        fn new(tag: &str) -> Self {
            let root = std::env::temp_dir().join(format!(
                "idisplay-backlight-test-{}-{tag}",
                std::process::id()
            ));
            let _ = fs::remove_dir_all(&root);
            fs::create_dir_all(&root).unwrap();
            Self(root)
        }

        fn device(&self, name: &str, kind: &str) {
            let device = self.0.join(name);
            fs::create_dir_all(&device).unwrap();
            fs::write(device.join("max_brightness"), "100\n").unwrap();
            fs::write(device.join("type"), format!("{kind}\n")).unwrap();
        }

        fn resolve(&self) -> PathBuf {
            resolve_backlight_root(Path::new(DEFAULT_BACKLIGHT_ROOT), &self.0)
        }
    }

    impl Drop for BacklightClass {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn backlight_falls_back_when_default_is_missing() {
        let class = BacklightClass::new("fallback");
        class.device("amdgpu_bl1", "raw");
        class.device("acpi_video1", "firmware");
        class.device("apple-panel-bl", "platform");
        assert_eq!(class.resolve(), class.0.join("acpi_video1"));

        let class = BacklightClass::new("ranked");
        class.device("amdgpu_bl0", "raw");
        class.device("gmux_backlight", "platform");
        assert_eq!(class.resolve(), class.0.join("gmux_backlight"));
    }

    #[test]
    fn backlight_keeps_requested_path_without_candidates() {
        let class = BacklightClass::new("empty");
        fs::create_dir_all(class.0.join("incomplete")).unwrap();
        assert_eq!(class.resolve(), Path::new(DEFAULT_BACKLIGHT_ROOT));

        let explicit = Path::new("/nonexistent/idisplay-backlight");
        class.device("acpi_video0", "firmware");
        assert_eq!(resolve_backlight_root(explicit, &class.0), explicit);
    }

    /// A backlight directory with two-digit values, so that the non-truncating
    /// sysfs write leaves a clean number in a plain file.
    fn panel(tag: &str, max: u32, raw: u32) -> (BacklightClass, Brightness) {
        let class = BacklightClass::new(tag);
        fs::write(class.0.join("max_brightness"), format!("{max}\n")).unwrap();
        fs::write(class.0.join("brightness"), format!("{raw}\n")).unwrap();
        let brightness = Brightness::open(&class.0).unwrap();
        (class, brightness)
    }

    fn backlight(class: &BacklightClass) -> String {
        fs::read_to_string(class.0.join("brightness")).unwrap()
    }

    /// Everything the video worker would read from its end of the pipe.
    fn worker_bytes(brightness: &Brightness) -> Vec<u8> {
        let mut bytes = Vec::new();
        let mut byte = 0_u8;
        while unsafe { libc::read(brightness.worker_fd(), (&mut byte as *mut u8).cast(), 1) } == 1 {
            bytes.push(byte);
        }
        bytes
    }

    #[test]
    fn open_reads_the_backlight_and_seeds_the_worker() {
        let (_class, brightness) = panel("open", 79, 79);
        assert_eq!(brightness.current().unwrap(), 64);
        assert_eq!(worker_bytes(&brightness), [64]);

        let class = BacklightClass::new("open-invalid");
        fs::write(class.0.join("max_brightness"), "0\n").unwrap();
        fs::write(class.0.join("brightness"), "0\n").unwrap();
        assert!(Brightness::open(&class.0).is_err());
        fs::write(class.0.join("max_brightness"), "50\n").unwrap();
        fs::write(class.0.join("brightness"), "51\n").unwrap();
        assert!(Brightness::open(&class.0).is_err());
    }

    #[test]
    fn a_change_moves_backlight_unit_and_worker_together() {
        let (class, brightness) = panel("set", 79, 79);
        assert_eq!(brightness.set(37).unwrap(), 37);
        assert_eq!(backlight(&class), "37\n");
        assert_eq!(brightness.current().unwrap(), 37);

        assert_eq!(brightness.step(BrightnessStep::Up).unwrap(), 41);
        assert_eq!(backlight(&class), "43\n");
        assert_eq!(brightness.step(BrightnessStep::FineDown).unwrap(), 40);
        assert_eq!(backlight(&class), "42\n");
        assert_eq!(brightness.current().unwrap(), 40);

        assert_eq!(worker_bytes(&brightness), [64, 37, 41, 40]);
    }

    #[test]
    fn below_the_floor_the_worker_dims_and_the_backlight_stays_at_zero() {
        let (_class, brightness) = panel("floor", 79, 79);
        assert_eq!(brightness.set(5).unwrap(), 5);
        assert_eq!(brightness.step(BrightnessStep::FineDown).unwrap(), 4);
        assert_eq!(brightness.current().unwrap(), 4);
        assert_eq!(worker_bytes(&brightness), [64, 5, 4]);
    }

    #[test]
    fn a_refused_change_leaves_all_three_untouched() {
        let (class, brightness) = panel("refused", 79, 79);
        assert!(brightness.set(65).is_err());
        assert_eq!(brightness.current().unwrap(), 64);
        assert_eq!(backlight(&class), "79\n");
        assert_eq!(worker_bytes(&brightness), [64]);
    }

    #[test]
    fn reseeding_leaves_the_worker_exactly_the_current_unit() {
        let (_class, brightness) = panel("reseed", 79, 79);
        brightness.set(20).unwrap();
        brightness.set(30).unwrap();
        brightness.reseed_worker().unwrap();
        assert_eq!(worker_bytes(&brightness), [30]);
        brightness.reseed_worker().unwrap();
        brightness.reseed_worker().unwrap();
        assert_eq!(worker_bytes(&brightness), [30]);
    }

    /// One client conversation, without a socket.
    struct Conversation {
        requests: io::Cursor<Vec<u8>>,
        responses: Vec<u8>,
    }

    impl Read for Conversation {
        fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
            self.requests.read(buffer)
        }
    }

    impl Write for Conversation {
        fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
            self.responses.write(bytes)
        }

        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    fn converse(brightness: &Brightness, requests: &[u8]) -> (io::Result<()>, Vec<u8>) {
        let mut conversation = Conversation {
            requests: io::Cursor::new(requests.to_vec()),
            responses: Vec::new(),
        };
        let result = handle_client(&mut conversation, brightness);
        (result, conversation.responses)
    }

    #[test]
    fn a_client_sets_steps_and_queries_until_it_hangs_up() {
        let (class, brightness) = panel("client", 79, 79);
        let (result, responses) = converse(&brightness, b"IDSBRS01\x25IDSBRT01\x01IDSBRQ01\x00");
        assert!(result.is_ok());
        assert_eq!(responses, b"IDSBRV01\x25IDSBRV01\x21IDSBRV01\x21");
        assert_eq!(backlight(&class), "31\n");
        assert_eq!(worker_bytes(&brightness), [64, 37, 33]);
    }

    #[test]
    fn night_shift_reaches_the_worker_and_survives_a_reseed() {
        let (_class, brightness) = panel("night", 79, 79);
        let (result, responses) = converse(&brightness, b"IDSNTQ01\x00IDSNTS01\x01IDSNTQ01\x00");
        assert!(result.is_ok());
        assert_eq!(responses, b"IDSNTR01\x00IDSNTR01\x01IDSNTR01\x01");
        assert_eq!(worker_bytes(&brightness), [64, WORKER_NIGHT_ON]);

        // A new worker gets the unit, then Night Shift on top.
        brightness.set(30).unwrap();
        brightness.reseed_worker().unwrap();
        assert_eq!(worker_bytes(&brightness), [30, WORKER_NIGHT_ON]);

        let (result, responses) = converse(&brightness, b"IDSNTS01\x00");
        assert!(result.is_ok());
        assert_eq!(responses, b"IDSNTR01\x00");
        assert_eq!(worker_bytes(&brightness), [WORKER_NIGHT_OFF]);
        brightness.reseed_worker().unwrap();
        assert_eq!(worker_bytes(&brightness), [30]);

        let (result, _) = converse(&brightness, b"IDSNTS01\x02");
        assert!(result.is_err());
    }

    #[test]
    fn worker_night_bytes_sit_above_every_brightness_unit() {
        assert_eq!(WORKER_NIGHT_OFF, 128);
        assert_eq!(WORKER_NIGHT_ON, 129);
        assert!(u32::from(WORKER_NIGHT_OFF) > BRIGHTNESS_FINE_STEPS);
    }

    #[test]
    fn a_malformed_request_ends_the_client_after_the_answers_so_far() {
        let (_class, brightness) = panel("malformed", 79, 79);
        let (result, responses) = converse(&brightness, b"IDSBRQ01\x00IDSXXX01\x00IDSBRS01\x25");
        assert_eq!(result.unwrap_err().kind(), io::ErrorKind::InvalidData);
        assert_eq!(responses, b"IDSBRV01\x40");
        assert_eq!(brightness.current().unwrap(), 64);

        let (result, responses) = converse(&brightness, b"IDSBRS01\x41");
        assert!(result.is_err());
        assert!(responses.is_empty());
    }

    #[test]
    fn protocol_accepts_steps_and_absolute_brightness() {
        let mut message = *b"IDSBRT01\x01";
        assert_eq!(
            parse_message(&message).unwrap(),
            ControlRequest::BrightnessStep(BrightnessStep::Down)
        );

        message[MESSAGE_MAGIC.len()] = COMMAND_BRIGHTNESS_UP;
        assert_eq!(
            parse_message(&message).unwrap(),
            ControlRequest::BrightnessStep(BrightnessStep::Up)
        );

        message[MESSAGE_MAGIC.len()] = COMMAND_BRIGHTNESS_FINE_DOWN;
        assert_eq!(
            parse_message(&message).unwrap(),
            ControlRequest::BrightnessStep(BrightnessStep::FineDown)
        );

        message[MESSAGE_MAGIC.len()] = COMMAND_BRIGHTNESS_FINE_UP;
        assert_eq!(
            parse_message(&message).unwrap(),
            ControlRequest::BrightnessStep(BrightnessStep::FineUp)
        );

        let mut set = *b"IDSBRS01\x25";
        assert_eq!(
            parse_message(&set).unwrap(),
            ControlRequest::SetBrightnessFineUnit(37)
        );
        set[MESSAGE_SET_MAGIC.len()] = 65;
        assert!(parse_message(&set).is_err());

        let query = *b"IDSBRQ01\x00";
        assert_eq!(
            parse_message(&query).unwrap(),
            ControlRequest::QueryBrightness
        );

        message[0] = b'X';
        assert!(parse_message(&message).is_err());
    }

    #[test]
    fn hybrid_mapping_uses_all_physical_levels_above_floor() {
        assert_eq!(logical_unit_to_raw(0, 79), 0);
        assert_eq!(logical_unit_to_raw(12, 79), 0);
        assert_eq!(logical_unit_to_raw(SOFTWARE_DIM_FLOOR_UNIT, 79), 0);
        assert_eq!(logical_unit_to_raw(64, 79), 79);

        for raw in 1..=79 {
            let unit = raw_to_logical_unit(raw, 79);
            assert!(unit > SOFTWARE_DIM_FLOOR_UNIT);
            assert!(unit <= BRIGHTNESS_FINE_STEPS);
        }
    }

    #[test]
    fn native_steps_continue_through_software_range() {
        assert_eq!(stepped_logical_brightness(64, BrightnessStep::Down), 60);
        assert_eq!(stepped_logical_brightness(13, BrightnessStep::Down), 9);
        assert_eq!(stepped_logical_brightness(1, BrightnessStep::FineDown), 0);
        assert_eq!(stepped_logical_brightness(0, BrightnessStep::FineUp), 1);
        assert_eq!(stepped_logical_brightness(64, BrightnessStep::Up), 64);
    }

    #[test]
    fn software_scale_is_identity_at_floor_and_zero_at_zero() {
        assert_eq!(software_scale_for_unit(0), 0.0);
        assert!((software_scale_for_unit(SOFTWARE_DIM_FLOOR_UNIT) - 1.0).abs() < f64::EPSILON);
        assert!(
            (software_scale_for_unit(6) - 6.0 / f64::from(SOFTWARE_DIM_FLOOR_UNIT)).abs()
                < f64::EPSILON
        );
    }

    #[test]
    fn brightness_response_contains_normalized_fine_unit() {
        let mut bytes = Vec::new();
        write_response(&mut bytes, RESPONSE_MAGIC, 37).unwrap();
        assert_eq!(bytes.len(), RESPONSE_SIZE);
        assert_eq!(&bytes[..RESPONSE_MAGIC.len()], RESPONSE_MAGIC);
        assert_eq!(bytes[RESPONSE_MAGIC.len()], 37);
    }

    #[test]
    fn magics_read_from_the_wire_header_are_the_published_ones() {
        assert_eq!(MESSAGE_MAGIC, b"IDSBRT01");
        assert_eq!(MESSAGE_SET_MAGIC, b"IDSBRS01");
        assert_eq!(MESSAGE_QUERY_MAGIC, b"IDSBRQ01");
        assert_eq!(RESPONSE_MAGIC, b"IDSBRV01");
        assert_eq!(VOLUME_SET_MAGIC, b"IDSVLS01");
        assert_eq!(VOLUME_RESPONSE_MAGIC, b"IDSVLR01");
        assert_eq!(MUTE_SET_MAGIC, b"IDSMTS01");
        assert_eq!(MUTE_RESPONSE_MAGIC, b"IDSMTR01");
        assert_eq!(NIGHT_SET_MAGIC, b"IDSNTS01");
        assert_eq!(NIGHT_QUERY_MAGIC, b"IDSNTQ01");
        assert_eq!(NIGHT_RESPONSE_MAGIC, b"IDSNTR01");
        assert_eq!(MESSAGE_SIZE, 9);
        assert_eq!(RESPONSE_SIZE, 9);
    }

    #[test]
    fn protocol_accepts_volume_and_mute_controls() {
        let volume = *b"IDSVLS01\x99";
        assert_eq!(
            parse_message(&volume).unwrap(),
            ControlRequest::SetVolumeUnit(153)
        );
        assert_eq!(volume_scalar(153), "0.600000");
        assert_eq!(volume_scalar(0), "0.000000");
        assert_eq!(volume_scalar(255), "1.000000");

        let mute = *b"IDSMTS01\x01";
        assert_eq!(parse_message(&mute).unwrap(), ControlRequest::SetMute(true));
        let unmute = *b"IDSMTS01\x00";
        assert_eq!(
            parse_message(&unmute).unwrap(),
            ControlRequest::SetMute(false)
        );

        let invalid_mute = *b"IDSMTS01\x02";
        assert!(parse_message(&invalid_mute).is_err());

        let mut response = Vec::new();
        write_response(&mut response, VOLUME_RESPONSE_MAGIC, 153).unwrap();
        assert_eq!(response, b"IDSVLR01\x99");
    }

    #[test]
    fn sysfs_value_is_sent_in_one_write_without_newline() {
        struct Recorder {
            calls: usize,
            bytes: Vec<u8>,
        }

        impl Write for Recorder {
            fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
                self.calls += 1;
                self.bytes.extend_from_slice(buf);
                Ok(buf.len())
            }

            fn flush(&mut self) -> io::Result<()> {
                Ok(())
            }
        }

        let mut recorder = Recorder {
            calls: 0,
            bytes: Vec::new(),
        };
        write_sysfs_value(&mut recorder, 74).unwrap();

        assert_eq!(recorder.calls, 1);
        assert_eq!(recorder.bytes, b"74");
    }
}
