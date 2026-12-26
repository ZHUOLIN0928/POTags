fn main() {
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        println!("cargo:rerun-if-changed=src/scan_events.m");
        println!("cargo:rerun-if-changed=src/image_io.m");
        println!("cargo:rerun-if-changed=src/video_io.m");
        println!("cargo:rerun-if-changed=src/video_audio.h");
        println!("cargo:rerun-if-changed=src/speech_asr.m");
        println!("cargo:rerun-if-changed=src/vault_auth.m");
        println!("cargo:rerun-if-changed=src/system_metrics.m");
        println!("cargo:rerun-if-changed=src/backup_audit/physical_disk.m");
        cc::Build::new()
            .file("src/scan_events.m")
            .file("src/image_io.m")
            .file("src/video_io.m")
            .file("src/speech_asr.m")
            .file("src/vault_auth.m")
            .file("src/system_metrics.m")
            .file("src/backup_audit/physical_disk.m")
            .flag("-fobjc-arc")
            .compile("potags_image");
        for framework in [
            "ImageIO",
            "CoreServices",
            "CoreGraphics",
            "Foundation",
            "CoreImage",
            "AVFoundation",
            "CoreMedia",
            "Speech",
            "LocalAuthentication",
            "IOKit",
            "Accelerate",
        ] {
            println!("cargo:rustc-link-lib=framework={framework}");
        }
    }
}
