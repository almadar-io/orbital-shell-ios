//! `orb-shell-ios`: the iOS shell as a program (`orbital_core::shell_protocol`).

use orbital_core_base::project::write_project;
use orbital_core_base::shell_protocol::{
    description, written_files, GenerateRequest, GenerateResponse, ShellDescription, ShellFailure, ShellOption, ShellProgram,
    CODE_BAD_REQUEST, CODE_GENERATE_FAILED,
};
use std::path::Path;

pub struct IosProgram;

fn resolved(request: &GenerateRequest) -> Result<orbital_core_base::schema::types::OrbitalSchema, ShellFailure> {
    request
        .resolved
        .clone()
        .ok_or_else(|| ShellFailure::new(CODE_BAD_REQUEST, "the ios shell needs the resolved program"))
}

impl ShellProgram for IosProgram {
    fn describe(&self) -> ShellDescription {
        description(
            "ios",
            env!("CARGO_PKG_VERSION"),
            true,
            vec![
                ShellOption {
                    name: "renderer".into(),
                    description: "iOS renderer: the native GPU app orbital-canvas draws".into(),
                    values: Some(vec!["native-gpu".into()]),
                    default: Some("native-gpu".into()),
                },
                ShellOption {
                    name: "backendUrl".into(),
                    description: "Server URL for the native GPU renderer".into(),
                    values: None,
                    default: None,
                },
                ShellOption {
                    name: "firebaseConfig".into(),
                    description: "Path to the app's GoogleService-Info.plist; compiles Google sign-in into the native GPU app".into(),
                    values: None,
                    default: None,
                },
            ],
        )
    }

    fn generate(&self, request: &GenerateRequest, output: &Path) -> Result<GenerateResponse, ShellFailure> {
        match request.options.get("renderer") {
            None => {}
            Some(serde_json::Value::String(value)) if value == "native-gpu" => {}
            _ => return Err(ShellFailure::new(CODE_BAD_REQUEST, "renderer must be native-gpu (the SwiftUI renderer is archived)")),
        }
        generate_native_gpu(request, output)
    }
}

fn generate_native_gpu(request: &GenerateRequest, output: &Path) -> Result<GenerateResponse, ShellFailure> {
    let schema = resolved(request)?;
    let themes = orbital_core_base::theme::ThemeSheet::from_options(&request.options).map_err(|e| ShellFailure::new(CODE_BAD_REQUEST, e))?;
    let language = orbital_core_base::language_data::language_bundle_json()
        .map_err(|e| ShellFailure::new(CODE_GENERATE_FAILED, format!("load installed language bundle: {e}")))?;
    let backend_url = match request.options.get("backendUrl") {
        None => None,
        Some(serde_json::Value::String(url)) if is_http_url(url) => Some(url.as_str()),
        _ => return Err(ShellFailure::new(CODE_BAD_REQUEST, "backendUrl must be an HTTP(S) URL")),
    };
    let firebase_config = match request.options.get("firebaseConfig") {
        None => None,
        Some(serde_json::Value::String(path)) => {
            let plist = std::fs::read_to_string(path)
                .map_err(|e| ShellFailure::new(CODE_BAD_REQUEST, format!("firebaseConfig {path}: {e}")))?;
            let scheme = crate::native_gpu::reversed_client_id(&plist).ok_or_else(|| {
                ShellFailure::new(CODE_BAD_REQUEST, format!("firebaseConfig {path} names no REVERSED_CLIENT_ID (is it a GoogleService-Info.plist?)"))
            })?;
            Some((plist, scheme))
        }
        _ => return Err(ShellFailure::new(CODE_BAD_REQUEST, "firebaseConfig must be a file path")),
    };
    let backend = crate::native_gpu::NativeGpuBackend::new(&schema, language, backend_url, &request.lazy, themes)
        .map_err(|e| ShellFailure::new(CODE_GENERATE_FAILED, format!("serialize resolved program: {e}")))?;
    let shell = crate::native_gpu::NativeGpuShell::new().map_err(|e| ShellFailure::new(CODE_GENERATE_FAILED, e.to_string()))?;
    let (backend, shell) = match firebase_config {
        Some((plist, scheme)) => (backend.with_firebase_config(plist), shell.with_sign_in(scheme)),
        None => (backend, shell),
    };
    let generated = write_project(&request.module, output, &shell, &backend, &request.write)?;
    Ok(GenerateResponse {
        files: written_files(&generated, orbital_core_base::shell::Shell::generated_dir(&shell)),
        warnings: generated.warnings,
        next_steps: vec![format!("cd {}", output.display()), "./orb-build.sh".to_string()],
    })
}

fn is_http_url(url: &str) -> bool {
    url::Url::parse(url).is_ok_and(|parsed| matches!(parsed.scheme(), "http" | "https") && parsed.host().is_some())
}
