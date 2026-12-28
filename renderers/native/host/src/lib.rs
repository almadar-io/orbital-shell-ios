#[cfg(target_os = "ios")]
fn bundle_file(name: &str) -> std::path::PathBuf {
    std::env::current_exe()
        .expect("iOS executable")
        .parent()
        .expect("iOS app bundle")
        .join(name)
}

#[cfg(target_os = "ios")]
#[no_mangle]
pub extern "C" fn orbital_native_ios_set_reduced_motion(reduced: bool) {
    orbital_client_dioxus::native::set_reduced_motion(reduced);
}

#[cfg(target_os = "ios")]
#[derive(serde::Deserialize)]
#[serde(tag = "mode", rename_all = "kebab-case", deny_unknown_fields)]
enum NativeHost {
    Embedded,
    Server {
        #[serde(rename = "backendUrl")]
        backend_url: String,
    },
}

#[cfg(target_os = "ios")]
#[no_mangle]
pub extern "C" fn orbital_native_ios_main() {
    let language =
        std::fs::read_to_string(bundle_file("language.json")).expect("bundled language.json");
    orbital_core::language_data::install_language_bundle(&language)
        .expect("install language bundle");
    let program = std::fs::read_to_string(bundle_file("program.orb")).expect("bundled program.orb");
    let host: NativeHost = serde_json::from_str(
        &std::fs::read_to_string(bundle_file("native-host.json"))
            .expect("bundled native-host.json"),
    )
    .expect("native-host.json contract");
    let program = orbital_core::schema::parse_schema(&program).expect("bundled program.orb");
    let bundled = std::fs::read_to_string(bundle_file(orbital_core::native_bundle::BUNDLED_FILES))
        .expect("bundled bundle-files.json");
    orbital_client_dioxus::native::register_bundled_files(&bundled, |path| {
        std::fs::read(bundle_file(path)).map_err(|e| e.to_string())
    })
    .expect("bundled files");
    let lazy: std::sync::Arc<dyn orbital_core::runtime::LazySource> =
        std::sync::Arc::new(orbital_core::runtime::FileLazySource::beside(&bundle_file("program.orb")));
    let css = orbital_client_dioxus::styles::compiled_stylesheets(
        std::fs::read_to_string(bundle_file(orbital_core::runtime::theme::THEME_SHEET_CSS_FILE)).expect("bundled themes.css"),
    );
    match host {
        NativeHost::Embedded => {
            let env = std::env::vars().collect();
            orbital_shell_rust::host::in_process::both_halves(program, std::path::Path::new("program.orb"), Some(lazy.clone()), &env)
                .and_then(|(mut client, host)| {
                    let traced = orbital_shell_rust::host::window_trace::asked_trace(&mut client, &env)?;
                    orbital_client_dioxus::native::start_on(client, host, traced, Some(lazy), css, "Native App")
                })
        }
        NativeHost::Server { backend_url } => {
            orbital_client_dioxus::native::start_server(program, &backend_url, Some(lazy), css, "Native App")
        }
    }
    .expect("native GPU mount");
}
