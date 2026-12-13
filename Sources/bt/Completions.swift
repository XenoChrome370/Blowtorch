import Foundation

/// Completion scripts are generated from `CommandTable`, the same list that
/// renders help.
public enum Completions {
    public static let shells = ["bash", "zsh", "fish"]

    public static func script(for shell: String) -> String? {
        switch shell {
        case "bash": return bash
        case "zsh": return zsh
        case "fish": return fish
        default: return nil
        }
    }

    private static var verbList: String {
        CommandTable.names.joined(separator: " ")
    }

    private static var bash: String {
        """
        _bt() {
            local cur prev words cword
            _init_completion || return
            local verbs="\(verbList)"
            if [[ $cword -eq 1 ]]; then
                COMPREPLY=( $(compgen -W "$verbs" -- "$cur") )
                return
            fi
            case "${words[1]}" in
                tune) COMPREPLY=( $(compgen -W "get set list reset" -- "$cur") ) ;;
                completions) COMPREPLY=( $(compgen -W "\(shells.joined(separator: " "))" -- "$cur") ) ;;
                help) COMPREPLY=( $(compgen -W "$verbs" -- "$cur") ) ;;
                logs) COMPREPLY=( $(compgen -W "--follow --lines" -- "$cur") ) ;;
                snuff) COMPREPLY=( $(compgen -W "--all --yes --dry" -- "$cur") ) ;;
                ignite) COMPREPLY=( $(compgen -W "--private --no-block --nozzle --blue" -- "$cur") ) ;;
                nozzle) COMPREPLY=( $(compgen -W "list create info rm --blue --user-agent --proxy --header" -- "$cur") ) ;;
                cookies) COMPREPLY=( $(compgen -W "list get set delete --domain --path --secure" -- "$cur") ) ;;
                storage) COMPREPLY=( $(compgen -W "list get set delete --area" -- "$cur") ) ;;
                fume) COMPREPLY=( $(compgen -W "--profile --cookies --storage --cache --ember --dry" -- "$cur") ) ;;
                spark) COMPREPLY=( $(compgen -W "--allow-net --timeout" -- "$cur") ) ;;
                solder) COMPREPLY=( $(compgen -W "--to" -- "$cur") ) ;;
                headers) COMPREPLY=( $(compgen -W "--reveal" -- "$cur") ) ;;
                export-nozzle) COMPREPLY=( $(compgen -W "--to" -- "$cur") ) ;;
                import-nozzle) COMPREPLY=( $(compgen -W "--as" -- "$cur") ) ;;
            esac
            COMPREPLY+=( $(compgen -W "--json --format --quiet --no-color --timeout --yes --dry" -- "$cur") )
        }
        complete -F _bt bt
        """
    }

    private static var zsh: String {
        """
        #compdef bt
        _bt() {
            local -a verbs
            verbs=(\(verbList))
            if (( CURRENT == 2 )); then
                _describe 'verb' verbs
                return
            fi
            case "${words[2]}" in
                tune) _values 'tune action' get set list reset ;;
                completions) _values 'shell' \(shells.joined(separator: " ")) ;;
                help) _describe 'verb' verbs ;;
                logs) _values 'flag' --follow --lines ;;
                snuff) _values 'flag' --all --yes --dry ;;
                ignite) _values 'flag' --private --no-block --nozzle --blue ;;
                nozzle) _values 'action' list create info rm --blue --user-agent --proxy --header ;;
                cookies) _values 'action' list get set delete --domain --path --secure ;;
                storage) _values 'action' list get set delete --area ;;
                fume) _values 'flag' --profile --cookies --storage --cache --ember --dry ;;
                spark) _values 'flag' --allow-net --timeout ;;
                solder) _values 'flag' --to ;;
                headers) _values 'flag' --reveal ;;
                export-nozzle) _values 'flag' --to ;;
                import-nozzle) _values 'flag' --as ;;
            esac
            _values 'global flag' --json --format --quiet --no-color --timeout --yes --dry
        }
        _bt "$@"
        """
    }

    private static var fish: String {
        var lines = ["complete -c bt -f"]
        for verb in CommandTable.verbs {
            lines.append(
                "complete -c bt -n '__fish_use_subcommand' -a '\(verb.name)' -d '\(escapeFish(verb.summary))'"
            )
        }
        lines.append("complete -c bt -n '__fish_seen_subcommand_from tune' -a 'get set list reset'")
        lines.append("complete -c bt -n '__fish_seen_subcommand_from nozzle' -a 'list create info rm'")
        lines.append("complete -c bt -n '__fish_seen_subcommand_from cookies' -a 'list get set delete'")
        lines.append("complete -c bt -n '__fish_seen_subcommand_from storage' -a 'list get set delete'")
        lines.append(
            "complete -c bt -n '__fish_seen_subcommand_from completions' -a '\(shells.joined(separator: " "))'"
        )
        for flag in ["--json", "--quiet", "--no-color", "--yes", "--dry", "--follow", "--blue", "--allow-net", "--reveal", "--secure", "--profile", "--cookies", "--storage", "--cache", "--ember"] {
            lines.append("complete -c bt -l \(String(flag.dropFirst(2)))")
        }
        for flag in ["--format", "--timeout", "--lines", "--nozzle", "--to", "--as", "--area", "--domain", "--path", "--user-agent", "--proxy", "--header"] {
            lines.append("complete -c bt -l \(String(flag.dropFirst(2))) -r")
        }
        return lines.joined(separator: "\n")
    }

    private static func escapeFish(_ text: String) -> String {
        text.replacingOccurrences(of: "'", with: "\\'")
    }
}
