use std::fs;

fn main() {
    let path = "../helper-macos/Sources/IDisplayWire/include/IDisplayWire.h";
    println!("cargo:rerun-if-changed={path}");
    let header = fs::read_to_string(path).expect("read iDisplay wire constants");
    for name in ["IDS_VIDEO_PORT", "IDS_CONTROL_PORT"] {
        let prefix = format!("#define {name} ");
        let value: u16 = header
            .lines()
            .find_map(|line| line.strip_prefix(&prefix))
            .expect("wire port is defined")
            .trim()
            .parse()
            .expect("wire port is a u16");
        println!("cargo:rustc-env={name}={value}");
    }
}
