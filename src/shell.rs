//! What the native GPU project writer shares: copying the template and filling its placeholders.

use orbital_core_base::shell::ShellError;
use orbital_core_base::str_utils::{split_to_pascal_case, to_title_case};
use std::path::Path;

pub(crate) fn copy_dir_recursive(src: &Path, dst: &Path) -> Result<(), ShellError> {
    orbital_core_base::shell::copy_dir_skipping(src, dst, &["generated", "build", "DerivedData", ".git"])
}

pub(crate) fn build_replacements(project_name: &str) -> std::collections::HashMap<&'static str, String> {
    let mut map = std::collections::HashMap::new();
    let package = to_package_name(project_name);
    let class_name = split_to_pascal_case(&package);
    let bundle_id = format!("com.orbital.{}", bundle_segment(&package));
    map.insert("{{APP_NAME}}", package.clone());
    map.insert("{{APP_PACKAGE}}", bundle_id);
    map.insert("{{APP_CLASS_NAME}}", class_name);
    map.insert("{{APP_TITLE}}", to_title_case(project_name));
    map.insert("{{PROJECT_NAME}}", project_name.to_string());
    map
}

pub(crate) fn replace_placeholders_in_dir(
    dir: &Path,
    replacements: &std::collections::HashMap<&str, String>,
) -> Result<(), ShellError> {
    orbital_core_base::shell::replace_placeholders_in_dir(dir, replacements, &["swift", "yml", "yaml", "json", "plist", "md", "txt", "sh", "xcconfig"])
}

/// A bundle id holds only ASCII letters, digits, hyphens and dots; Apple's signing refuses an underscore.
fn bundle_segment(package: &str) -> String {
    package.chars().filter(|c| c.is_ascii_alphanumeric() || *c == '_').map(|c| if c == '_' { '-' } else { c }).collect()
}

pub(crate) fn to_package_name(s: &str) -> String {
    s.to_lowercase()
        .replace(['-', ' '], "_")
        .replace(|c: char| !c.is_alphanumeric() && c != '_', "")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_bundle_id_is_reverse_dns_apple_signing_accepts() {
        let valid = |id: &str| id.chars().all(|c| c.is_ascii_alphanumeric() || c == '.' || c == '-');
        for (name, id) in [
            ("todo-app", "com.orbital.todo-app"),
            ("osama_site", "com.orbital.osama-site"),
            ("My App 2", "com.orbital.my-app-2"),
            ("café-menu", "com.orbital.caf-menu"),
        ] {
            let bundle = build_replacements(name)["{{APP_PACKAGE}}"].clone();
            assert_eq!(bundle, id, "{name}");
            assert!(valid(&bundle), "{bundle}");
        }
        assert_eq!(build_replacements("osama_site")["{{APP_NAME}}"], "osama_site", "control: the Xcode target name keeps its underscores");
    }

    #[test]
    fn test_to_package_name() {
        assert_eq!(to_package_name("My-App"), "my_app");
        assert_eq!(to_package_name("hello world"), "hello_world");
    }

    fn temp_dir(label: &str) -> std::path::PathBuf {
        let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos();
        std::env::temp_dir().join(format!("orbital_ios_shell_test_{label}_{}_{nanos}", std::process::id()))
    }

    #[test]
    fn the_template_copy_leaves_out_derived_data_and_fills_swift_placeholders() {
        let src = temp_dir("copy_src");
        let out = temp_dir("copy_out");
        std::fs::create_dir_all(src.join("DerivedData")).unwrap();
        std::fs::create_dir_all(src.join("App")).unwrap();
        std::fs::write(src.join("DerivedData/cache"), "x").unwrap();
        std::fs::write(src.join("App/Main.swift"), "// {{APP_NAME}}").unwrap();
        copy_dir_recursive(&src, &out).unwrap();
        assert!(!out.join("DerivedData").exists());
        let replacements = std::collections::HashMap::from([("{{APP_NAME}}", "demo".to_string())]);
        replace_placeholders_in_dir(&out, &replacements).unwrap();
        assert_eq!(std::fs::read_to_string(out.join("App/Main.swift")).unwrap(), "// demo");
        let _ = std::fs::remove_dir_all(&src);
        let _ = std::fs::remove_dir_all(&out);
    }
}
