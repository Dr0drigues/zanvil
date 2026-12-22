# ==============================================================================
# Git Completions - Completions pour les commandes git bulk et hooks_*
# ==============================================================================

(( $+functions[compdef] )) || return 0

# Completion pour zanvil-git-bulk
_git_bulk_cmd() {
    local -a actions
    actions=(
        'status:Statut de tous les repos'
        'pull:Pull tous les repos'
        'push:Push tous les repos'
        'fetch:Fetch tous les repos'
        'commit:Commit les repos modifies'
        'checkout:Switch tous les repos sur une branche'
        'stash:Stash/restore les repos dirty'
        'branch:Gestion de branches multi-repos'
        'log:Historique condense multi-repos'
        'merge:Merge une branche dans tous les repos'
        'prune:Nettoie les branches stale (gone/merged)'
        'clean:Supprime les fichiers untracked'
        'reset:Reset sur upstream'
    )

    _arguments \
        '1:action:->actions' \
        '-d[Dossier a scanner]:directory:_directories' \
        '-m[Message de commit]:message:' \
        '-r[Recherche recursive]' \
        '-b[Cree la branche (checkout)]' \
        '-n[Dry-run]' \
        '--dry-run[Dry-run]' \
        '--apply[Execute (prune/branch/clean/reset)]' \
        '--force[reset : abandonne aussi les commits en avance]' \
        '--abort[Abort les merges en cours]' \
        '--since[Filtrer par date (log)]:date:' \
        '--author[Filtrer par auteur (log)]:author:' \
        '-h[Aide]'

    case "$state" in
        actions)
            _describe 'action' actions
            ;;
    esac
}
compdef _git_bulk_cmd zanvil-git-bulk gbulk gbco gbst gbbr gbl gbm gbprune

_hooks_cmd() {
    local hooks_dir
    hooks_dir=$(git rev-parse --path-format=absolute --git-path hooks 2>/dev/null)

    local hooks=()
    if [[ -d "$hooks_dir" ]]; then
        hooks=(${(f)"$(ls "$hooks_dir" 2>/dev/null | grep -v '\.sample$')"})
    fi

    _arguments \
        '1:hook:(${hooks[@]})'
}
_hooks_remove_cmd() {
    _hooks_cmd
    compadd -- --global
}
_hooks_install_cmd() {
    _arguments '--global[gitleaks pre-commit for every repo]' '--force[replace another global core.hooksPath]'
}
compdef _hooks_remove_cmd hooks_remove
compdef _hooks_install_cmd hooks_install
compdef _hooks_cmd hooks_disable
compdef _hooks_cmd hooks_enable
compdef _hooks_cmd hooks_edit

_zanvil_mr_fanout() {
    _arguments \
        '(-m --mode)'{-m,--mode}'[Strategie]:mode:((cherry\:"HEAD" range\:"<from>..HEAD" patch\:"diff du worktree"))' \
        '--from[Base du range]:revision:' \
        '*'{-t,--target}'[Branche cible]:branche:->branches' \
        '--all[Toutes les branches sans prompt]' \
        '(-T --title)'{-T,--title}'[Titre de la MR]:titre:' \
        '(-D --description)'{-D,--description}'[Description]:texte:' \
        '--description-file[Description depuis un fichier]:fichier:_files' \
        '--branch-prefix[Prefixe des branches]:prefixe:' \
        '--no-push[Branches locales seulement]' \
        '--no-mr[Push sans MR]' \
        '(-n --dry-run)'{-n,--dry-run}'[Simulation]' \
        '--draft[MR en draft]' \
        '--strict[Arret au premier echec]' \
        '--commit[Commit a cherry-picker]:sha:' \
        '--pull[Fetch avant]' \
        '--update[Mettre a jour les branches existantes]' \
        '--pattern[Motif des branches cibles]:motif:' \
        '(-h --help)'{-h,--help}'[Aide]'
    [[ "$state" == branches ]] && { local -a br=(${(f)"$(git for-each-ref --format='%(refname:short)' refs/heads refs/remotes 2>/dev/null)"}); _describe branche br; }
}
compdef _zanvil_mr_fanout zanvil-mr-fanout
