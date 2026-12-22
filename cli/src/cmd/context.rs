use serde::Deserialize;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

/// Outputs a one-line Kubernetes context summary for Starship.
/// Format: ☸ alias/namespace (or context/namespace if no alias)
/// Outputs nothing if no context is set.
/// Reads the kubeconfig directly (two kubectl spawns cost ~50 ms per prompt); falls back to
/// kubectl when a file does not parse, so the prompt never breaks.
pub fn run() {
    let (context, namespace) = match read_kubeconfig(&kubeconfig_paths()) {
        Ok(Some(found)) => found,
        Ok(None) => return,
        Err(()) => match get_current_context() {
            Some(c) => (c, get_current_namespace()),
            None => return,
        },
    };
    let namespace = namespace.unwrap_or_else(|| "default".to_string());
    let aliases = load_aliases();
    let display = display_name(&context, &aliases);
    print!("☸ {}/{}", display, namespace);
}

/// First alias in file order pointing to the context, else its shortened name.
fn display_name<'a>(context: &'a str, aliases: &'a [(String, String)]) -> &'a str {
    aliases
        .iter()
        .find(|(_, v)| v == context)
        .map(|(k, _)| k.as_str())
        .unwrap_or_else(|| shorten_context(context))
}

#[derive(Deserialize, Default)]
struct KubeConfig {
    #[serde(rename = "current-context")]
    current_context: Option<String>,
    contexts: Option<Vec<NamedContext>>,
}

#[derive(Deserialize)]
struct NamedContext {
    name: String,
    context: Option<ContextBody>,
}

#[derive(Deserialize)]
struct ContextBody {
    namespace: Option<String>,
}

/// $KUBECONFIG (colon-separated) or ~/.kube/config, like kubectl.
fn kubeconfig_paths() -> Vec<PathBuf> {
    match std::env::var_os("KUBECONFIG") {
        Some(v) if !v.is_empty() => std::env::split_paths(&v).filter(|p| !p.as_os_str().is_empty()).collect(),
        _ => vec![PathBuf::from(std::env::var("HOME").unwrap_or_default()).join(".kube/config")],
    }
}

/// Current context and its namespace, merged like kubectl: the first file setting
/// current-context wins, and so does the first file defining a context name. Missing files
/// are skipped; Err when a file does not parse.
fn read_kubeconfig(paths: &[PathBuf]) -> Result<Option<(String, Option<String>)>, ()> {
    let mut configs = Vec::new();
    for path in paths {
        let Ok(content) = fs::read_to_string(path) else { continue };
        if content.trim().is_empty() {
            continue;
        }
        configs.push(serde_yaml::from_str::<KubeConfig>(&content).map_err(|_| ())?);
    }
    let Some(context) = configs
        .iter()
        .filter_map(|c| c.current_context.as_deref())
        .find(|c| !c.is_empty())
    else {
        return Ok(None);
    };
    let namespace = configs
        .iter()
        .flat_map(|c| c.contexts.iter().flatten())
        .find(|nc| nc.name == context)
        .and_then(|nc| nc.context.as_ref()?.namespace.clone())
        .filter(|ns| !ns.is_empty());
    Ok(Some((context.to_string(), namespace)))
}

fn get_current_context() -> Option<String> {
    let output = Command::new("kubectl")
        .args(["config", "current-context"])
        .output()
        .ok()?;

    if !output.status.success() {
        return None;
    }

    let ctx = String::from_utf8(output.stdout).ok()?.trim().to_string();
    if ctx.is_empty() { None } else { Some(ctx) }
}

fn get_current_namespace() -> Option<String> {
    let output = Command::new("kubectl")
        .args([
            "config", "view", "--minify",
            "-o", "jsonpath={..namespace}",
        ])
        .output()
        .ok()?;

    if !output.status.success() {
        return None;
    }

    let ns = String::from_utf8(output.stdout).ok()?.trim().to_string();
    if ns.is_empty() { None } else { Some(ns) }
}

/// Load kube context aliases from ~/.kube/.context_aliases, in file order
fn load_aliases() -> Vec<(String, String)> {
    let path = PathBuf::from(std::env::var("HOME").unwrap_or_default()).join(".kube/.context_aliases");
    parse_aliases(&path)
}

fn parse_aliases(path: &Path) -> Vec<(String, String)> {
    let Ok(content) = fs::read_to_string(path) else { return Vec::new() };
    content
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .filter_map(|l| l.split_once('='))
        .map(|(a, c)| (a.to_string(), c.to_string()))
        .collect()
}

/// Shorten a kube context name by taking the last segment after `/` or `-`.
fn shorten_context(context: &str) -> &str {
    context
        .rsplit_once('/')
        .map(|(_, last)| last)
        .unwrap_or_else(|| {
            context
                .rsplit_once('-')
                .map(|(_, last)| last)
                .unwrap_or(context)
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write(dir: &Path, name: &str, content: &str) -> PathBuf {
        let p = dir.join(name);
        fs::write(&p, content).unwrap();
        p
    }

    fn tmp(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("zanvil-ctx-{}-{}", name, std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn single_file_with_namespace() {
        let d = tmp("single");
        let f = write(&d, "config", "apiVersion: v1\ncurrent-context: aks-app-dev-001\ncontexts:\n- name: other\n  context: {namespace: nope}\n- name: aks-app-dev-001\n  context:\n    cluster: c\n    namespace: shop\n");
        assert_eq!(read_kubeconfig(&[f]), Ok(Some(("aks-app-dev-001".into(), Some("shop".into())))));
    }

    #[test]
    fn namespace_unset_or_context_undefined() {
        let d = tmp("nons");
        let f = write(&d, "config", "current-context: a\ncontexts:\n- name: a\n  context:\n    cluster: c\n");
        assert_eq!(read_kubeconfig(&[f]), Ok(Some(("a".into(), None))));
        let g = write(&d, "config2", "current-context: ghost\ncontexts: null\n");
        assert_eq!(read_kubeconfig(&[g]), Ok(Some(("ghost".into(), None))));
    }

    #[test]
    fn list_takes_current_context_from_the_first_file_setting_it() {
        let d = tmp("list");
        let a = write(&d, "a", "current-context: \"\"\ncontexts:\n- name: b-ctx\n  context: {namespace: from-a}\n");
        let b = write(&d, "b", "current-context: b-ctx\ncontexts:\n- name: b-ctx\n  context: {namespace: from-b}\n");
        let c = write(&d, "c", "current-context: c-ctx\n");
        let missing = d.join("missing");
        assert_eq!(
            read_kubeconfig(&[missing, a, b, c]),
            Ok(Some(("b-ctx".into(), Some("from-a".into()))))
        );
    }

    #[test]
    fn no_context_and_unparsable_file() {
        let d = tmp("bad");
        let empty = write(&d, "empty", "");
        assert_eq!(read_kubeconfig(&[empty]), Ok(None));
        let bad = write(&d, "bad", "contexts: [unclosed\n");
        assert_eq!(read_kubeconfig(&[bad]), Err(()));
    }

    #[test]
    fn duplicate_aliases_use_the_first_in_file_order() {
        let d = tmp("alias");
        let f = write(&d, "aliases", "# c\nzz=aks-app-dev-001\naa=aks-app-dev-001\nmm=aks-app-dev-001\n");
        let aliases = parse_aliases(&f);
        assert_eq!(display_name("aks-app-dev-001", &aliases), "zz");
        assert_eq!(display_name("aks-other-prd", &aliases), "prd");
    }
}
