use clap::{Args, ValueEnum};
use colored::*;
use regex::Regex;
use std::io::{Read, Write};
use std::path::PathBuf;
use std::process::{Command, Stdio};

#[derive(Clone, Copy, Debug, PartialEq, ValueEnum)]
pub enum Mode {
    /// Cherry-pick le commit HEAD sur chaque branche cible
    Cherry,
    /// Cherry-pick un range <from>..HEAD sur chaque branche cible
    Range,
    /// Capture le diff du worktree (staged+unstaged) et l'applique sur chaque branche cible
    Patch,
}

#[derive(Args, Debug)]
pub struct MrFanoutArgs {
    /// Strategie de propagation (defaut: patch si le worktree a des modifications, sinon cherry)
    #[arg(value_enum, short, long)]
    pub mode: Option<Mode>,
    /// Base du range (mode range uniquement)
    #[arg(long, default_value = "HEAD~1")]
    pub from: String,
    /// Branches cibles (repete). Si absent, selection interactive.
    #[arg(short, long)]
    pub target: Vec<String>,
    /// Selectionner toutes les branches matching sans prompt
    #[arg(long)]
    pub all: bool,
    /// Titre de la MR/PR
    #[arg(short = 'T', long)]
    pub title: Option<String>,
    /// Description de la MR/PR (texte direct)
    #[arg(short = 'D', long)]
    pub description: Option<String>,
    /// Description depuis un fichier
    #[arg(long, value_name = "PATH")]
    pub description_file: Option<String>,
    /// Prefix custom du nom de branche (default: git config user.name slugifie)
    #[arg(long)]
    pub branch_prefix: Option<String>,
    /// Ne pas push, uniquement creer les branches localement
    #[arg(long)]
    pub no_push: bool,
    /// Push sans creer de MR
    #[arg(long)]
    pub no_mr: bool,
    /// Afficher ce qui serait fait sans rien executer
    #[arg(short = 'n', long)]
    pub dry_run: bool,
    /// Creer la MR/PR en draft
    #[arg(long)]
    pub draft: bool,
    /// Arreter au premier echec (defaut: continuer et resumer a la fin)
    #[arg(long)]
    pub strict: bool,
    /// SHA d'un commit specifique a cherry-picker (defaut: HEAD en mode cherry)
    #[arg(long, value_name = "SHA")]
    pub commit: Option<String>,
    /// Fetch origin avant de creer les branches (met a jour les refs distantes)
    #[arg(long)]
    pub pull: bool,
    /// Mettre a jour les branches existantes (reset + reapply + force push, sans creer de MR)
    #[arg(long)]
    pub update: bool,
    /// Pattern regex custom pour la detection des branches d'env
    /// (defaut: devaz2|devaz|dev|qlfaz(-[a-z]+)?|qlf(-[a-z]+)?|ppaz|pprd|prodaz|prod|prd)
    #[arg(long)]
    pub pattern: Option<String>,
}

const DEFAULT_PATTERN: &str = r"^(devaz2|devaz|dev|qlfaz(-[a-z]+)?|qlf(-[a-z]+)?|ppaz|pprd|prodaz|prod|prd)$";
const FORBIDDEN_KEYWORDS: &[&str] = &["feature", "fix", "hotfix", "release", "feat", "chore"];

#[derive(Debug, Clone)]
enum Provider {
    Github,
    Gitlab,
}

struct Outcome {
    target: String,
    branch: String,
    status: StepStatus,
    message: String,
}

enum StepStatus {
    Ok,
    Skipped,
    Failed,
}

pub fn run(args: MrFanoutArgs) {
    super::print_header("mr fanout");

    if let Err(e) = ensure_in_git_repo() {
        die(&e);
    }

    let provider = match detect_provider() {
        Ok(p) => p,
        Err(e) => die(&e),
    };
    println!(
        "{} {}",
        "provider:".dimmed(),
        match provider {
            Provider::Github => "github (gh)".cyan(),
            Provider::Gitlab => "gitlab (glab)".cyan(),
        }
    );

    let original_branch = match git_current_branch() {
        Some(b) => b,
        None => die("HEAD detached, abort. Switch sur une branche d'abord."),
    };
    println!("{} {}", "current:  ".dimmed(), original_branch.cyan());

    let dirty = !is_worktree_clean();
    let mode = pick_mode(args.mode, args.commit.is_some(), dirty);
    if !matches!(mode, Mode::Patch) && dirty {
        die("Working tree dirty. Commit/stash d'abord, ou utilisez --mode patch.");
    }

    let pattern_str = args.pattern.as_deref().unwrap_or(DEFAULT_PATTERN);
    let pattern = match Regex::new(pattern_str) {
        Ok(r) => r,
        Err(e) => die(&format!("Pattern regex invalide: {}", e)),
    };

    // Fetch d'abord pour avoir des refs a jour
    if !args.dry_run {
        print!("{} ", "fetching origin...".dimmed());
        std::io::stdout().flush().ok();
        let _ = run_cmd("git", &["fetch", "--prune", "origin"]);
        println!("{}", "ok".green());
    }

    let candidates = list_env_branches(&pattern);
    if candidates.is_empty() {
        die(&format!(
            "Aucune branche distante ne matche le pattern {}",
            pattern_str
        ));
    }

    let targets = if !args.target.is_empty() {
        // Validation: tous les targets fournis doivent exister
        let mut sel = Vec::new();
        for t in &args.target {
            if candidates.contains(t) {
                sel.push(t.clone());
            } else {
                eprintln!("{} branche cible '{}' introuvable (origin)", "✘".red(), t);
                std::process::exit(1);
            }
        }
        sel
    } else if args.all {
        candidates.clone()
    } else {
        match select_targets_interactive(&candidates) {
            Some(t) => t,
            None => {
                println!("{}", "aucune cible selectionnee, abandon".dimmed());
                return;
            }
        }
    };

    if targets.is_empty() {
        die("aucune cible.");
    }

    println!(
        "{} {}",
        "targets:  ".dimmed(),
        targets.join(", ").cyan()
    );

    // Title (requis en creation, optionnel en update)
    let title = match args.title.clone() {
        Some(t) if !t.trim().is_empty() => t,
        _ if args.update => String::new(), // pas de prompt en update
        _ => match prompt_line("Titre de la MR") {
            Some(t) if !t.trim().is_empty() => t,
            _ => die("Titre requis."),
        },
    };

    // Slug (vide en update sans -T : on découvre la branche sur origin)
    let slug = slugify(&title);
    if !args.update {
        if slug.is_empty() { die("Titre vide apres slugification."); }
        if let Err(e) = ensure_no_forbidden(&slug) { die(&e); }
    }

    // Description
    // En update la MR existe deja, pas de prompt description sauf si -D/--description-file explicite
    let description = if args.update && args.description.is_none() && args.description_file.is_none() {
        String::new()
    } else {
        resolve_description(&args, &title)
    };

    // Branch prefix
    let prefix = match args.branch_prefix.clone() {
        Some(p) => slugify(&p),
        None => match git_user_slug() {
            Some(u) => u,
            None => die("Impossible de deriver le prefix (git config user.name vide). Utiliser --branch-prefix."),
        },
    };
    if let Err(e) = ensure_no_forbidden(&prefix) {
        die(&e);
    }

    // Affichage du plan
    // En update : résoudre les noms de branches réels depuis origin maintenant
    let resolved: Vec<(String, Option<String>)> = targets
        .iter()
        .map(|t| {
            if args.update {
                (t.clone(), find_update_branch(&prefix, t, &slug).unwrap_or_else(|e| die(&e)))
            } else {
                (t.clone(), Some(format!("{}_{}_{}", prefix, t, slug)))
            }
        })
        .collect();

    // Capture du changement : sert au test a blanc, et a l'application en mode patch
    let head_sha = match &args.commit {
        Some(sha) => git_rev_parse(sha).unwrap_or_else(|_| die(&format!("commit introuvable: {}", sha))),
        None => git_rev_parse("HEAD").unwrap_or_else(|_| die("git rev-parse HEAD a echoue")),
    };
    let from_sha = if matches!(mode, Mode::Range) {
        match git_rev_parse(&args.from) {
            Ok(s) => Some(s),
            Err(e) => die(&format!("git rev-parse {} a echoue: {}", args.from, e)),
        }
    } else {
        None
    };
    let patch = match (mode, &args.commit) {
        (Mode::Patch, None) => capture_worktree_patch(),
        (Mode::Range, _) => capture_diff_patch(from_sha.as_deref().unwrap(), &head_sha),
        _ => capture_diff_patch(&format!("{}^", head_sha), &head_sha),
    };
    let patch_path = patch.unwrap_or_else(|e| die(&e));

    // Test a blanc : chaque cible recoit le patch dans un index temporaire
    let checks: Vec<Option<Result<(), String>>> = resolved
        .iter()
        .map(|(t, b)| {
            let base = if args.update { b.as_deref()? } else { t.as_str() };
            Some(dry_apply(&patch_path, &format!("origin/{}", base)))
        })
        .collect();

    println!();
    println!("{}", "─".repeat(60).dimmed());
    if !title.is_empty() {
        println!("{} {}", "title:".dimmed(), title.bold());
        println!("{} {}", "slug: ".dimmed(), slug.cyan());
    }
    let why = match (args.mode, mode) {
        (Some(_), _) => "",
        (None, Mode::Patch) => " (auto : modifications non commitees)",
        (None, _) => " (auto)",
    };
    println!("{} {}{}", "mode: ".dimmed(), format!("{:?}", mode).to_lowercase().cyan(), why.dimmed());
    if let Some(sha) = &args.commit {
        println!("{} {}", "commit:".dimmed(), sha.cyan());
    }
    if matches!(mode, Mode::Range) {
        println!("{} {}", "from: ".dimmed(), args.from.cyan());
    }
    let files = patch_files(&patch_path);
    println!("{} {} fichier(s)", "diff: ".dimmed(), files.len());
    for f in &files {
        println!("        {}", f.dimmed());
    }
    println!("{}", "─".repeat(60).dimmed());
    for ((t, branch_opt), check) in resolved.iter().zip(&checks) {
        if args.update {
            match branch_opt {
                Some(b) => println!(
                    "  {} {} {} {}",
                    "↻".cyan(), t.cyan(), "update".dimmed(), b.yellow()
                ),
                None => println!(
                    "  {} {} {}",
                    "–".dimmed(), t.dimmed(), "skip (aucune MR trouvée sur origin)".dimmed()
                ),
            }
        } else {
            let new_branch = branch_opt.as_deref().unwrap();
            let mr_title = format!("[{}] {}", env_label(t), title);
            println!(
                "  {} {} {} {}",
                "→".dimmed(), t.cyan(), "as".dimmed(), new_branch.green()
            );
            println!("    {} {}", "MR:".dimmed(), mr_title.bold());
        }
        match check {
            Some(Ok(())) => println!("    {} {}", "✔".green(), "s'applique".dimmed()),
            Some(Err(e)) => println!("    {} {}", "✘".red(), format!("conflit : {}", e).red()),
            None => {}
        }
    }
    println!("{}", "─".repeat(60).dimmed());

    let mut outcomes: Vec<Outcome> = Vec::new();
    let mut runnable: Vec<(String, Option<String>)> = Vec::new();
    for ((t, b), check) in resolved.into_iter().zip(checks) {
        match check {
            Some(Err(e)) => outcomes.push(Outcome {
                target: t,
                branch: b.unwrap_or_default(),
                status: StepStatus::Skipped,
                message: format!("conflit au test a blanc : {}", e),
            }),
            _ => runnable.push((t, b)),
        }
    }
    let excluded = outcomes.len();

    if args.dry_run {
        let _ = std::fs::remove_file(&patch_path);
        println!("{} dry-run, rien execute", "·".dimmed());
        return;
    }
    if runnable.iter().all(|(_, b)| b.is_none()) {
        let _ = std::fs::remove_file(&patch_path);
        die("aucune cible compatible.");
    }

    let question = if excluded > 0 {
        format!("Continuer sur les {} branche(s) compatible(s) ?", runnable.len())
    } else {
        "Continuer ?".to_string()
    };
    if !confirm(&question, true) {
        let _ = std::fs::remove_file(&patch_path);
        println!("{}", "annule".dimmed());
        return;
    }

    // Fetch origin pour mettre a jour les refs distantes avant de creer les branches
    if args.pull {
        print!("{} git fetch origin... ", "·".dimmed());
        let r = run_cmd("git", &["fetch", "origin"]);
        if r.ok {
            println!("{}", "ok".green());
        } else {
            println!("{}", "warn: fetch failed, on continue".yellow());
        }
    }

    // Stash in patch mode, --commit included: `git add -A` in apply_patch would otherwise
    // commit unrelated uncommitted work into the first target. cherry/range need a clean tree.
    let stashed = if matches!(mode, Mode::Patch) {
        match stash_worktree() {
            Ok(b) => b,
            Err(e) => die(&e),
        }
    } else {
        false
    };

    for (target, branch_opt) in &runnable {
        let new_branch = match branch_opt {
            Some(b) => b.clone(),
            None => {
                // Pas de branche trouvée en mode update : skip sans switch
                outcomes.push(Outcome {
                    target: target.clone(),
                    branch: String::new(),
                    status: StepStatus::Skipped,
                    message: "aucune MR trouvée sur origin".into(),
                });
                continue;
            }
        };
        println!();
        println!(
            "{} {} {}",
            "▶".cyan(),
            target.bold(),
            format!("→ {}", new_branch).dimmed()
        );

        let mr_title = format!("[{}] {}", env_label(target), title);
        let outcome = process_target(
            target,
            &new_branch,
            &args,
            mode,
            &provider,
            &patch_path,
            &head_sha,
            from_sha.as_deref(),
            &mr_title,
            &description,
        );

        let stop = args.strict && matches!(outcome.status, StepStatus::Failed);
        outcomes.push(outcome);
        if stop {
            eprintln!("{}", "strict mode: arret au premier echec".red());
            break;
        }
    }

    // Restore
    if let Err(e) = restore_state(&original_branch, stashed) {
        eprintln!("{} {}", "✘".red(), e);
    }
    let _ = std::fs::remove_file(&patch_path);

    // Summary
    println!();
    println!("{}", "─".repeat(60).dimmed());
    println!("{}", "Summary".bold());
    let mut ok = 0;
    let mut fail = 0;
    let mut skip = 0;
    for o in &outcomes {
        let (sym, color) = match o.status {
            StepStatus::Ok => {
                ok += 1;
                ("✔", "green")
            }
            StepStatus::Skipped => {
                skip += 1;
                ("·", "dim")
            }
            StepStatus::Failed => {
                fail += 1;
                ("✘", "red")
            }
        };
        let symbol = match color {
            "green" => sym.green(),
            "red" => sym.red(),
            _ => sym.dimmed(),
        };
        println!(
            "  {} {:<14} {:<40} {}",
            symbol,
            o.target.cyan(),
            o.branch.dimmed(),
            o.message
        );
    }
    println!("{}", "─".repeat(60).dimmed());
    println!(
        "{} ok  {} skip  {} fail",
        ok.to_string().green(),
        skip.to_string().dimmed(),
        fail.to_string().red()
    );

    if fail > 0 {
        std::process::exit(1);
    }
}

// One call per target; a struct for these values would only be passed here.
#[allow(clippy::too_many_arguments)]
fn process_target(
    target: &str,
    new_branch: &str,
    args: &MrFanoutArgs,
    mode: Mode,
    provider: &Provider,
    patch_path: &std::path::Path,
    head_sha: &str,
    from_sha: Option<&str>,
    title: &str,
    description: &str,
) -> Outcome {
    // 1. Positionnement sur la branche de travail
    let r = if args.update {
        // Mode update : la branche existe sur origin (verifie en amont)
        if branch_exists_local(new_branch) {
            let s = run_cmd("git", &["switch", new_branch]);
            if !s.ok {
                return Outcome {
                    target: target.into(), branch: new_branch.into(),
                    status: StepStatus::Failed,
                    message: format!("switch failed: {}", s.stderr.trim()),
                };
            }
            // Reset sur origin/{mr_branch} (pas origin/{target}) pour conserver les commits existants
            run_cmd("git", &["reset", "--hard", &format!("origin/{}", new_branch)])
        } else {
            // Branche sur origin mais pas locale — checkout depuis la MR distante
            run_cmd("git", &["switch", "-c", new_branch, &format!("origin/{}", new_branch)])
        }
    } else {
        // Mode normal : la branche ne doit pas exister
        if branch_exists_local(new_branch) {
            return Outcome {
                target: target.into(), branch: new_branch.into(),
                status: StepStatus::Skipped,
                message: "branche locale deja existante (utiliser --update pour ecraser)".into(),
            };
        }
        run_cmd("git", &["switch", "-c", new_branch, &format!("origin/{}", target)])
    };
    if !r.ok {
        return Outcome {
            target: target.into(),
            branch: new_branch.into(),
            status: StepStatus::Failed,
            message: format!("switch/reset failed: {}", r.stderr.trim()),
        };
    }

    // 3. Apply changes
    let apply_result = match mode {
        Mode::Cherry => apply_cherry(head_sha),
        Mode::Range => apply_range(from_sha.unwrap(), head_sha),
        Mode::Patch => apply_patch(patch_path, title),
    };

    if let Err(e) = apply_result {
        // Rollback : abort eventuel + delete branch
        let _ = run_cmd("git", &["cherry-pick", "--abort"]);
        let _ = run_cmd("git", &["am", "--abort"]);
        let _ = run_cmd("git", &["reset", "--hard", "HEAD"]);
        // Jette la branche cassee (en update, la branche vit sur origin : on la garde)
        if !args.update {
            let _ = run_cmd("git", &["switch", "--detach"]);
            let _ = run_cmd("git", &["branch", "-D", new_branch]);
        }
        return Outcome {
            target: target.into(),
            branch: new_branch.into(),
            status: StepStatus::Failed,
            message: format!("apply failed: {}", e),
        };
    }

    // 4. Push
    if args.no_push {
        return Outcome {
            target: target.into(),
            branch: new_branch.into(),
            status: StepStatus::Ok,
            message: "branche creee (no-push)".into(),
        };
    }

    let push_args: Vec<&str> = if args.update {
        vec!["push", "--force-with-lease", "origin", new_branch]
    } else {
        vec!["push", "-u", "origin", new_branch]
    };
    let r = run_cmd("git", &push_args);
    if !r.ok {
        return Outcome {
            target: target.into(),
            branch: new_branch.into(),
            status: StepStatus::Failed,
            message: format!("push failed: {}", r.stderr.trim()),
        };
    }

    // En mode update la MR existe deja, le push suffit a la mettre a jour
    if args.update {
        return Outcome {
            target: target.into(),
            branch: new_branch.into(),
            status: StepStatus::Ok,
            message: "branche mise a jour (force push)".into(),
        };
    }

    if args.no_mr {
        return Outcome {
            target: target.into(),
            branch: new_branch.into(),
            status: StepStatus::Ok,
            message: "pushed (no-mr)".into(),
        };
    }

    // 5. MR/PR
    let mr_url = match provider {
        Provider::Github => create_github_pr(new_branch, target, title, description, args.draft),
        Provider::Gitlab => create_gitlab_mr(new_branch, target, title, description, args.draft),
    };

    match mr_url {
        Ok(url) => Outcome {
            target: target.into(),
            branch: new_branch.into(),
            status: StepStatus::Ok,
            message: url,
        },
        Err(e) => Outcome {
            target: target.into(),
            branch: new_branch.into(),
            status: StepStatus::Failed,
            message: format!("mr create failed: {}", e),
        },
    }
}

fn apply_cherry(sha: &str) -> Result<(), String> {
    let r = run_cmd("git", &["cherry-pick", sha]);
    if r.ok {
        Ok(())
    } else {
        Err(r.stderr.trim().to_string())
    }
}

fn apply_range(from: &str, to: &str) -> Result<(), String> {
    let range = format!("{}..{}", from, to);
    let r = run_cmd("git", &["cherry-pick", &range]);
    if r.ok {
        Ok(())
    } else {
        Err(r.stderr.trim().to_string())
    }
}

fn apply_patch(patch_path: &std::path::Path, title: &str) -> Result<(), String> {
    if !patch_path.exists() {
        return Err("patch introuvable".into());
    }
    // Tente git apply (binary + 3way)
    let r = run_cmd(
        "git",
        &[
            "apply",
            "--3way",
            "--whitespace=nowarn",
            patch_path.to_str().unwrap(),
        ],
    );
    if !r.ok {
        return Err(format!("git apply: {}", r.stderr.trim()));
    }
    let r = run_cmd("git", &["add", "-A"]);
    if !r.ok {
        return Err(format!("git add: {}", r.stderr.trim()));
    }
    let r = run_cmd("git", &["commit", "-m", title]);
    if !r.ok {
        return Err(format!("git commit: {}", r.stderr.trim()));
    }
    Ok(())
}

/// Capture `git diff <from> <to> --binary` dans un fichier temporaire.
fn capture_diff_patch(from: &str, to: &str) -> Result<PathBuf, String> {
    let r = Command::new("git")
        .args(["diff", from, to, "--binary"])
        .output()
        .map_err(|e| format!("git diff: {}", e))?;
    if !r.status.success() {
        return Err(String::from_utf8_lossy(&r.stderr).to_string());
    }
    if r.stdout.is_empty() {
        return Err(format!("aucun changement entre {} et {}", short(from), short(to)));
    }
    write_patch(&r.stdout)
}

/// Capture le diff du worktree (suivis + non suivis) sans toucher l'index de l'utilisateur.
fn capture_worktree_patch() -> Result<PathBuf, String> {
    let index = TempIndex::new("capture");
    index.git(&["read-tree", "HEAD"])?;
    index.git(&["add", "--all"])?;
    let out = index.git(&["diff", "--cached", "HEAD", "--binary"])?;
    if out.is_empty() {
        return Err("aucun changement dans le worktree".into());
    }
    write_patch(&out)
}

fn write_patch(bytes: &[u8]) -> Result<PathBuf, String> {
    let path = std::env::temp_dir().join(format!("mr-fanout-{}.patch", std::process::id()));
    std::fs::write(&path, bytes).map_err(|e| format!("write patch: {}", e))?;
    Ok(path)
}

fn short(rev: &str) -> &str {
    &rev[..rev.len().min(8)]
}

/// Applique le patch (3-way, comme le vrai passage) sur `base` dans un index jetable.
/// Err porte les fichiers en conflit.
fn dry_apply(patch_path: &std::path::Path, base: &str) -> Result<(), String> {
    let index = TempIndex::new("check");
    index.git(&["read-tree", base])?;
    if index.git(&["apply", "--cached", "--3way", patch_path.to_str().unwrap()]).is_ok() {
        return Ok(());
    }
    let unmerged = index.git(&["ls-files", "-u"]).unwrap_or_default();
    let mut files: Vec<String> = String::from_utf8_lossy(&unmerged)
        .lines()
        .filter_map(|l| l.split('\t').nth(1).map(String::from))
        .collect();
    files.dedup();
    if files.is_empty() {
        Err("le patch ne s'applique pas".into())
    } else {
        Err(files.join(", "))
    }
}

/// Fichiers touches par le patch, avec leurs lignes ajoutees/retirees.
fn patch_files(patch_path: &std::path::Path) -> Vec<String> {
    let r = run_cmd("git", &["apply", "--numstat", patch_path.to_str().unwrap()]);
    r.stdout
        .lines()
        .filter_map(|l| {
            let mut it = l.splitn(3, '\t');
            let (a, d, f) = (it.next()?, it.next()?, it.next()?);
            Some(if a == "-" { format!("{} (binaire)", f) } else { format!("{} +{} -{}", f, a, d) })
        })
        .collect()
}

/// Index git jetable, hors du depot (un fichier dans le worktree finirait dans le patch).
struct TempIndex(PathBuf);

impl TempIndex {
    fn new(tag: &str) -> Self {
        TempIndex(std::env::temp_dir().join(format!("mr-fanout-{}-{}.index", std::process::id(), tag)))
    }

    fn git(&self, args: &[&str]) -> Result<Vec<u8>, String> {
        let o = Command::new("git")
            .args(args)
            .env("GIT_INDEX_FILE", &self.0)
            .output()
            .map_err(|e| format!("git: {}", e))?;
        if o.status.success() {
            Ok(o.stdout)
        } else {
            Err(String::from_utf8_lossy(&o.stderr).trim().to_string())
        }
    }
}

impl Drop for TempIndex {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
        let _ = std::fs::remove_file(self.0.with_extension("index.lock"));
    }
}

fn stash_worktree() -> Result<bool, String> {
    if is_worktree_clean() {
        return Ok(false);
    }
    let r = run_cmd(
        "git",
        &["stash", "push", "-u", "-m", "mr-fanout temporary stash"],
    );
    if !r.ok {
        return Err(format!("stash failed: {}", r.stderr.trim()));
    }
    Ok(true)
}

fn restore_state(original_branch: &str, stashed: bool) -> Result<(), String> {
    let r = run_cmd("git", &["switch", original_branch]);
    if !r.ok {
        return Err(format!(
            "switch back to {} failed: {}",
            original_branch,
            r.stderr.trim()
        ));
    }
    if stashed {
        let r = run_cmd("git", &["stash", "pop"]);
        if !r.ok {
            return Err(format!("stash pop failed: {}", r.stderr.trim()));
        }
    }
    Ok(())
}

fn is_worktree_clean() -> bool {
    let r = Command::new("git")
        .args(["status", "--porcelain"])
        .output();
    match r {
        Ok(o) => o.stdout.is_empty(),
        Err(_) => false,
    }
}

fn branch_exists_local(name: &str) -> bool {
    let r = Command::new("git")
        .args(["show-ref", "--verify", "--quiet", &format!("refs/heads/{}", name)])
        .status();
    matches!(r, Ok(s) if s.success())
}

/// Cherche sur origin la branche {prefix}_{target}_{slug} a mettre a jour.
fn find_update_branch(prefix: &str, target: &str, slug: &str) -> Result<Option<String>, String> {
    let r = Command::new("git")
        .args(["ls-remote", "--heads", "origin"])
        .output()
        .map_err(|e| format!("git ls-remote: {}", e))?;
    let branches: Vec<String> = String::from_utf8_lossy(&r.stdout)
        .lines()
        .filter_map(|line| line.split_whitespace().nth(1)?.strip_prefix("refs/heads/").map(String::from))
        .collect();
    pick_update_branch(prefix, target, slug, &branches)
}

/// With a slug (title given), only the exact {prefix}_{target}_{slug} branch is accepted:
/// a prefix match could be another MR, and update force-pushes it. Without a slug, the
/// single branch starting with {prefix}_{target}_ is taken; several are an error.
fn pick_update_branch(prefix: &str, target: &str, slug: &str, branches: &[String]) -> Result<Option<String>, String> {
    if !slug.is_empty() {
        let exact = format!("{}_{}_{}", prefix, target, slug);
        return Ok(branches.iter().find(|b| **b == exact).cloned());
    }
    let start = format!("{}_{}_", prefix, target);
    let found: Vec<&String> = branches.iter().filter(|b| b.starts_with(&start)).collect();
    match found.as_slice() {
        [] => Ok(None),
        [one] => Ok(Some((*one).clone())),
        many => Err(format!(
            "several branches match {}* on origin, pass -T to pick one: {}",
            start,
            many.iter().map(|b| b.as_str()).collect::<Vec<_>>().join(", ")
        )),
    }
}

fn ensure_in_git_repo() -> Result<(), String> {
    let r = Command::new("git")
        .args(["rev-parse", "--is-inside-work-tree"])
        .output()
        .map_err(|e| format!("git: {}", e))?;
    if !r.status.success() {
        return Err("Pas dans un repo Git.".into());
    }
    Ok(())
}

fn detect_provider() -> Result<Provider, String> {
    let r = Command::new("git")
        .args(["remote", "get-url", "origin"])
        .output()
        .map_err(|e| format!("git remote: {}", e))?;
    if !r.status.success() {
        return Err("Pas de remote 'origin'.".into());
    }
    let url = String::from_utf8_lossy(&r.stdout).trim().to_lowercase();
    if url.contains("github.com") {
        if !command_exists("gh") {
            return Err("github detecte mais 'gh' introuvable. brew install gh".into());
        }
        Ok(Provider::Github)
    } else if url.contains("gitlab") {
        if !command_exists("glab") {
            return Err("gitlab detecte mais 'glab' introuvable. brew install glab".into());
        }
        Ok(Provider::Gitlab)
    } else {
        Err(format!("Provider inconnu pour l'URL: {}", url))
    }
}

fn command_exists(name: &str) -> bool {
    Command::new("which")
        .arg(name)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

fn git_current_branch() -> Option<String> {
    let r = Command::new("git")
        .args(["branch", "--show-current"])
        .output()
        .ok()?;
    if !r.status.success() {
        return None;
    }
    let s = String::from_utf8_lossy(&r.stdout).trim().to_string();
    if s.is_empty() {
        None
    } else {
        Some(s)
    }
}

fn git_rev_parse(rev: &str) -> Result<String, String> {
    let r = Command::new("git")
        .args(["rev-parse", rev])
        .output()
        .map_err(|e| e.to_string())?;
    if !r.status.success() {
        return Err(String::from_utf8_lossy(&r.stderr).trim().to_string());
    }
    Ok(String::from_utf8_lossy(&r.stdout).trim().to_string())
}

fn git_user_slug() -> Option<String> {
    let r = Command::new("git")
        .args(["config", "--get", "user.name"])
        .output()
        .ok()?;
    if !r.status.success() {
        return None;
    }
    let s = String::from_utf8_lossy(&r.stdout).trim().to_string();
    if s.is_empty() {
        return None;
    }
    Some(slugify(&s))
}

fn list_env_branches(pattern: &Regex) -> Vec<String> {
    let r = match Command::new("git")
        .args(["for-each-ref", "--format=%(refname:short)", "refs/remotes/origin"])
        .output()
    {
        Ok(o) => o,
        Err(_) => return Vec::new(),
    };
    if !r.status.success() {
        return Vec::new();
    }
    let mut out = Vec::new();
    for line in String::from_utf8_lossy(&r.stdout).lines() {
        let s = line.trim();
        if s.is_empty() {
            continue;
        }
        // Strip "origin/" prefix
        let name = match s.strip_prefix("origin/") {
            Some(n) => n,
            None => s,
        };
        if name == "HEAD" {
            continue;
        }
        if pattern.is_match(name) {
            out.push(name.to_string());
        }
    }
    out.sort();
    out.dedup();
    out
}

fn select_targets_interactive(candidates: &[String]) -> Option<Vec<String>> {
    if !command_exists("fzf") {
        // Fallback texte
        println!();
        println!("{}", "Branches detectees:".bold());
        for (i, b) in candidates.iter().enumerate() {
            println!("  {} {}", format!("{:>2}.", i + 1).dimmed(), b);
        }
        let line = prompt_line("Indices separes par des virgules (ou 'all', vide=annuler)")?;
        let trimmed = line.trim();
        if trimmed.is_empty() {
            return None;
        }
        if trimmed.eq_ignore_ascii_case("all") {
            return Some(candidates.to_vec());
        }
        let mut sel = Vec::new();
        for tok in trimmed.split(|c: char| c == ',' || c.is_whitespace()) {
            if tok.is_empty() {
                continue;
            }
            match tok.parse::<usize>() {
                Ok(n) if n >= 1 && n <= candidates.len() => sel.push(candidates[n - 1].clone()),
                _ => {
                    eprintln!("indice invalide: {}", tok);
                    return None;
                }
            }
        }
        return Some(sel);
    }

    let input = candidates.join("\n");
    let mut child = Command::new("fzf")
        .args([
            "--multi",
            "--height=40%",
            "--reverse",
            "--prompt=targets> ",
            "--header=TAB pour multi-select, ENTER pour valider",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .ok()?;
    {
        let stdin = child.stdin.as_mut()?;
        stdin.write_all(input.as_bytes()).ok()?;
    }
    let out = child.wait_with_output().ok()?;
    if !out.status.success() {
        return None;
    }
    let sel: Vec<String> = String::from_utf8_lossy(&out.stdout)
        .lines()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();
    if sel.is_empty() {
        None
    } else {
        Some(sel)
    }
}

/// Derive le label d'environnement depuis le nom de branche cible.
/// Ex: devaz2 → DEV-UNSTABLE, qlfaz-b → QLF-B, ppaz → PREPROD
/// Sans --mode explicite : patch s'il y a des modifications non commitees (et pas de --commit), sinon cherry.
fn pick_mode(explicit: Option<Mode>, commit_given: bool, dirty: bool) -> Mode {
    explicit.unwrap_or(if dirty && !commit_given { Mode::Patch } else { Mode::Cherry })
}

fn env_label(branch: &str) -> String {
    if branch == "devaz2" {
        return "DEV-UNSTABLE".into();
    }
    if branch == "devaz" || branch == "dev" {
        return "DEV".into();
    }
    if branch == "ppaz" || branch == "pprd" {
        return "PREPROD".into();
    }
    if branch == "prodaz" || branch == "prod" || branch == "prd" {
        return "PROD".into();
    }
    for prefix in &["qlfaz", "qlf"] {
        if let Some(rest) = branch.strip_prefix(prefix) {
            return if rest.is_empty() {
                "QLF".into()
            } else if let Some(suf) = rest.strip_prefix('-') {
                format!("QLF-{}", suf.to_uppercase())
            } else {
                "QLF".into()
            };
        }
    }
    branch.to_uppercase()
}

/// Prefixe des lignes d'aide du modele : `#` seul effacait aussi les titres Markdown
/// (`## Contexte`) que l'utilisateur ecrit dans la description.
const COMMENT: &str = "#~";

fn resolve_description(args: &MrFanoutArgs, title: &str) -> String {
    if let Some(d) = &args.description {
        return d.clone();
    }
    if let Some(p) = &args.description_file {
        return std::fs::read_to_string(p).unwrap_or_else(|e| die(&format!("read {}: {}", p, e)));
    }
    // Edition interactive via $EDITOR
    let editor = std::env::var("EDITOR").unwrap_or_else(|_| "vi".into());
    let path = std::env::temp_dir().join(format!("mr-fanout-desc-{}.md", std::process::id()));
    let template = format!(
        "{}\n\n{} Description (les lignes commencant par {} seront ignorees)\n{} Titre: {}\n",
        "", COMMENT, COMMENT, COMMENT, title
    );
    std::fs::write(&path, template).ok();
    let status = Command::new(&editor).arg(&path).status();
    if status.map(|s| !s.success()).unwrap_or(true) {
        die("editeur ferme avec erreur");
    }
    let mut buf = String::new();
    std::fs::File::open(&path)
        .and_then(|mut f| f.read_to_string(&mut buf))
        .ok();
    let _ = std::fs::remove_file(&path);
    let cleaned: String = buf
        .lines()
        .filter(|l| !l.trim_start().starts_with(COMMENT))
        .collect::<Vec<_>>()
        .join("\n");
    cleaned.trim().to_string()
}

fn create_github_pr(
    head: &str,
    base: &str,
    title: &str,
    body: &str,
    draft: bool,
) -> Result<String, String> {
    let mut args: Vec<&str> = vec![
        "pr", "create", "--base", base, "--head", head, "--title", title, "--body", body,
    ];
    if draft {
        args.push("--draft");
    }
    let r = Command::new("gh")
        .args(&args)
        .output()
        .map_err(|e| format!("gh: {}", e))?;
    if !r.status.success() {
        return Err(String::from_utf8_lossy(&r.stderr).trim().to_string());
    }
    Ok(String::from_utf8_lossy(&r.stdout).trim().to_string())
}

fn create_gitlab_mr(
    source: &str,
    target: &str,
    title: &str,
    description: &str,
    draft: bool,
) -> Result<String, String> {
    let title_owned;
    let title_eff: &str = if draft && !title.starts_with("Draft:") {
        title_owned = format!("Draft: {}", title);
        title_owned.as_str()
    } else {
        title
    };
    let mut args: Vec<&str> = vec![
        "mr",
        "create",
        "--source-branch",
        source,
        "--target-branch",
        target,
        "--title",
        title_eff,
        "--description",
        description,
        "--remove-source-branch",
        "--squash-before-merge",
        "--yes",
    ];
    if draft {
        args.push("--draft");
    }
    let r = Command::new("glab")
        .args(&args)
        .output()
        .map_err(|e| format!("glab: {}", e))?;
    if !r.status.success() {
        return Err(String::from_utf8_lossy(&r.stderr).trim().to_string());
    }
    // glab affiche l'URL de la MR sur stdout/stderr selon les versions
    let stdout = String::from_utf8_lossy(&r.stdout).to_string();
    let stderr = String::from_utf8_lossy(&r.stderr).to_string();
    let url = stdout
        .lines()
        .chain(stderr.lines())
        .find(|l| l.contains("http"))
        .map(|s| s.trim().to_string())
        .unwrap_or_else(|| "MR creee".into());
    Ok(url)
}

fn slugify(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut last_dash = false;
    for c in s.chars() {
        if c.is_ascii_alphanumeric() {
            for lc in c.to_lowercase() {
                out.push(lc);
            }
            last_dash = false;
        } else if !last_dash && !out.is_empty() {
            out.push('-');
            last_dash = true;
        }
    }
    out.trim_end_matches('-').to_string()
}

fn ensure_no_forbidden(s: &str) -> Result<(), String> {
    let lower = s.to_lowercase();
    for kw in FORBIDDEN_KEYWORDS {
        // Cherche le mot complet (precede/suivi de '-' ou bord)
        let pat = format!(r"(^|[-_/]){}([-_/]|$)", regex::escape(kw));
        if Regex::new(&pat).unwrap().is_match(&lower) {
            return Err(format!(
                "'{}' contient le mot interdit '{}' (CI sensible)",
                s, kw
            ));
        }
    }
    Ok(())
}

fn prompt_line(label: &str) -> Option<String> {
    print!("{} ", format!("{}:", label).bold());
    std::io::stdout().flush().ok();
    let mut buf = String::new();
    std::io::stdin().read_line(&mut buf).ok()?;
    Some(buf.trim_end_matches(['\n', '\r']).to_string())
}

fn confirm(label: &str, default_yes: bool) -> bool {
    let suffix = if default_yes { "[Y/n]" } else { "[y/N]" };
    print!("{} {} ", label.bold(), suffix.dimmed());
    std::io::stdout().flush().ok();
    let mut buf = String::new();
    if std::io::stdin().read_line(&mut buf).is_err() {
        return false;
    }
    let s = buf.trim().to_lowercase();
    if s.is_empty() {
        return default_yes;
    }
    matches!(s.as_str(), "y" | "yes" | "o" | "oui")
}

struct CmdResult {
    ok: bool,
    stderr: String,
    #[allow(dead_code)]
    stdout: String,
}

fn run_cmd(prog: &str, args: &[&str]) -> CmdResult {
    match Command::new(prog).args(args).output() {
        Ok(o) => CmdResult {
            ok: o.status.success(),
            stderr: String::from_utf8_lossy(&o.stderr).into_owned(),
            stdout: String::from_utf8_lossy(&o.stdout).into_owned(),
        },
        Err(e) => CmdResult {
            ok: false,
            stderr: e.to_string(),
            stdout: String::new(),
        },
    }
}

fn die(msg: &str) -> ! {
    eprintln!("{} {}", "✘".red(), msg.red());
    std::process::exit(1);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn prd_is_prod_and_pprd_stays_preprod() {
        let re = Regex::new(DEFAULT_PATTERN).unwrap();
        for b in ["dev", "qlf", "pprd", "prd", "prod"] {
            assert!(re.is_match(b), "{b}");
        }
        assert!(!re.is_match("prd-old"));
        assert_eq!(env_label("prd"), "PROD");
        assert_eq!(env_label("pprd"), "PREPROD");
    }

    #[test]
    fn mode_follows_the_worktree_unless_explicit() {
        assert_eq!(pick_mode(None, false, true), Mode::Patch);
        assert_eq!(pick_mode(None, false, false), Mode::Cherry);
        assert_eq!(pick_mode(None, true, true), Mode::Cherry);
        assert_eq!(pick_mode(Some(Mode::Range), false, true), Mode::Range);
    }

    #[test]
    fn update_branch_never_falls_back_to_another_mr() {
        let b = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        let two = b(&["me_dev_other-mr", "me_dev_my-fix", "me_qlf_my-fix"]);
        assert_eq!(pick_update_branch("me", "dev", "my-fix", &two), Ok(Some("me_dev_my-fix".into())));
        assert_eq!(pick_update_branch("me", "dev", "missing", &two), Ok(None));
        assert!(pick_update_branch("me", "dev", "", &two).is_err());
        assert_eq!(pick_update_branch("me", "qlf", "", &two), Ok(Some("me_qlf_my-fix".into())));
        assert_eq!(pick_update_branch("me", "prd", "", &two), Ok(None));
    }
}
