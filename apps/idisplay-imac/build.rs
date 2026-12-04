use std::fs;

fn main() {
    let path = "../helper-macos/Sources/IDisplayWire/include/IDisplayWire.h";
    println!("cargo:rerun-if-changed={path}");
    let header = fs::read_to_string(path).expect("read iDisplay wire constants");
    for name in ["IDS_WORKER_NIGHT_OFF", "IDS_WORKER_NIGHT_ON"] {
        let value: u8 = definition(&header, name)
            .parse()
            .expect("worker pipe byte is a u8");
        println!("cargo:rustc-env={name}={value}");
    }
    for name in ["IDS_VIDEO_PORT", "IDS_CONTROL_PORT"] {
        let value: u16 = definition(&header, name)
            .parse()
            .expect("wire port is a u16");
        println!("cargo:rustc-env={name}={value}");
    }
    let size = definition(&header, "IDS_CONTROL_MESSAGE_SIZE")
        .trim_end_matches('u')
        .parse::<usize>()
        .expect("control message size is a number");
    println!("cargo:rustc-env=IDS_CONTROL_MESSAGE_SIZE={size}");
    for name in [
        "IDS_BRIGHTNESS_STEP_MAGIC",
        "IDS_BRIGHTNESS_SET_MAGIC",
        "IDS_BRIGHTNESS_QUERY_MAGIC",
        "IDS_BRIGHTNESS_VALUE_MAGIC",
        "IDS_VOLUME_SET_MAGIC",
        "IDS_VOLUME_VALUE_MAGIC",
        "IDS_MUTE_SET_MAGIC",
        "IDS_MUTE_VALUE_MAGIC",
        "IDS_NIGHT_SET_MAGIC",
        "IDS_NIGHT_QUERY_MAGIC",
        "IDS_NIGHT_VALUE_MAGIC",
    ] {
        let magic = definition(&header, name)
            .strip_prefix('"')
            .and_then(|text| text.strip_suffix('"'))
            .expect("wire magic is a string literal");
        assert_eq!(magic.len(), 8, "{name} is eight bytes");
        println!("cargo:rustc-env={name}={magic}");
    }
}

/// The text after `#define NAME ` on the line that defines it.
fn definition<'a>(header: &'a str, name: &str) -> &'a str {
    let prefix = format!("#define {name} ");
    header
        .lines()
        .find_map(|line| line.strip_prefix(&prefix))
        .unwrap_or_else(|| panic!("{name} is defined in the wire header"))
        .trim()
}
