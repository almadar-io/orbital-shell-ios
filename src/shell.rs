//! What the native GPU project writer shares: copying the template and filling its placeholders.

use orbital_core_base::shell::ShellError;
use orbital_core_base::str_utils::{split_to_pascal_case, to_title_case};
use std::path::Path;

pub(crate) fn copy_dir_recursive(src: &Path, dst: &Path) -> Result<(), ShellError> {
    if !dst.exists() {
        std::fs::create_dir_all(dst)?;
    }

    for entry in std::fs::read_dir(src)? {
        let entry = entry?;
        let src_path = entry.path();
        let dst_path = dst.join(entry.file_name());
        let file_name = entry.file_name();
        let file_name_str = file_name.to_string_lossy();

        if file_name_str == "generated"
            || file_name_str == "build"
            || file_name_str == "DerivedData"
            || file_name_str == ".git"
        {
            continue;
        }

        if src_path.is_dir() {
            copy_dir_recursive(&src_path, &dst_path)?;
        } else {
            std::fs::copy(&src_path, &dst_path)?;
        }
    }

    Ok(())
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
    for entry in std::fs::read_dir(dir)? {
        let entry = entry?;
        let path = entry.path();
        if path.is_dir() {
            replace_placeholders_in_dir(&path, replacements)?;
            continue;
        }

        let ext = path.extension().and_then(|e| e.to_str()).unwrap_or("");
        let is_text = matches!(
            ext,
            "swift" | "yml" | "yaml" | "json" | "plist" | "md" | "txt" | "sh" | "xcconfig"
        );
        if !is_text {
            continue;
        }

        let content = std::fs::read_to_string(&path)?;
        let mut updated = content;
        for (placeholder, value) in replacements {
            updated = updated.replace(placeholder, value);
        }
        std::fs::write(&path, updated)?;
    }
    Ok(())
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
}
