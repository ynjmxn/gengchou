use winres::WindowsResource;

fn require_u16_component(name: &str) {
    let value = std::env::var(name).unwrap_or_else(|_| panic!("{name} is missing"));
    value
        .parse::<u16>()
        .unwrap_or_else(|_| panic!("{name} must parse as an unsigned 16-bit integer"));
}

fn main() {
    println!("cargo:rerun-if-changed=Cargo.toml");
    println!("cargo:rerun-if-changed=src/icons/icon.ico");

    require_u16_component("CARGO_PKG_VERSION_MAJOR");
    require_u16_component("CARGO_PKG_VERSION_MINOR");
    require_u16_component("CARGO_PKG_VERSION_PATCH");

    // Embed the icon and richer PE version metadata into the executable.
    // FileVersion / ProductVersion strings and numeric version fields come from
    // the locked winres defaults, which read the Cargo package version.
    let mut res = WindowsResource::new();
    res.set_icon("src/icons/icon.ico").set_manifest(
        r#"
<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
  <trustInfo xmlns="urn:schemas-microsoft-com:asm.v3">
    <security>
      <requestedPrivileges>
        <requestedExecutionLevel level="asInvoker" uiAccess="false"/>
      </requestedPrivileges>
    </security>
  </trustInfo>
  <dependency>
    <dependentAssembly>
      <assemblyIdentity
        type="win32"
        name="Microsoft.Windows.Common-Controls"
        version="6.0.0.0"
        processorArchitecture="*"
        publicKeyToken="6595b64144ccf1df"
        language="*"
      />
    </dependentAssembly>
  </dependency>
</assembly>
"#,
    );

    res.compile().expect("Failed to compile Windows resources");
}
