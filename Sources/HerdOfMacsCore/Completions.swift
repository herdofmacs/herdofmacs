import Foundation

/// Shell completions made from the command table. They complete fixed words only, never session or host names.
struct Completions {
    let all: [Command]
    static func script(_ shell: String, for commands: [Command] = Command.offered) throws -> String { try Completions(all: commands).script(shell) }
    private func script(_ shell: String) throws -> String {
        switch shell {
        case "bash": return bash()
        case "zsh": return zsh()
        case "fish": return fish()
        default: throw VitalsError("Completions exist for bash, zsh and fish")
        }
    }
    private var verbs: [String] { all.reduce(into: []) { if !$0.contains($1.verb) { $0.append($1.verb) } } }
    private func commands(_ verb: String) -> [Command] { all.filter { $0.verb == verb } }
    /// Every way to type the command, or the verb alone when it has only one.
    private func spellings(_ command: Command) -> [String]? {
        commands(command.verb).count == 1 ? nil : command.nounSpellings.map { "\(command.verb) \($0)" }
    }
    /// What can follow the command, other than its options.
    private func values(_ command: Command) -> [String] {
        switch command.name {
        case "run command": return BotCommand.all.map(\.name)
        case "help": return verbs
        default: return command.operands.flatMap(Command.choices)
        }
    }
    private func takesDirectory(_ command: Command) -> Bool { command.operands.contains("[directory]") }
    /// A `case` pattern for the typed verb and noun, in bash and zsh.
    private func pattern(_ command: Command) -> String {
        spellings(command)?.map { "\"\($0)\"" }.joined(separator: " | ") ?? "\"\(command.verb) \"*"
    }
    private func indented(_ lines: [String], _ spaces: Int) -> String {
        lines.flatMap { $0.components(separatedBy: "\n") }.map { String(repeating: " ", count: spaces) + $0 }.joined(separator: "\n")
    }

    private func bash() -> String {
        let nouns = verbs.filter { !commands($0)[0].noun.isEmpty }.map { "2:\($0)) words='\(commands($0).map(\.noun).joined(separator: " "))' ;;" }
        let rest = all.compactMap { command -> String? in
            let words = (command.options.map(\.name) + values(command)).joined(separator: " ")
            guard !words.isEmpty || takesDirectory(command) else { return nil }
            let set = ["words='\(words)'"] + (takesDirectory(command) ? ["directories=1"] : [])
            let values = command.options.filter { !$0.value.isEmpty && !$0.valueIsOptional }.map { "\($0.name)) words='\($0.choices.joined(separator: " "))' directories= ;;" }
            let body = [set.joined(separator: " ")] + (values.isEmpty ? [] : ["case $previous in\n\(indented(values, 4))\nesac"]) + [";;"]
            return "\(pattern(command)))\n" + indented(body, 4)
        }
        return """
        # bash completion for herd, made by `herd print completions bash`.
        _herd() {
            local word=${COMP_WORDS[COMP_CWORD]} previous=${COMP_WORDS[COMP_CWORD-1]} verb=${COMP_WORDS[1]} words= directories=
            local IFS=$' \\t\\n'
            COMPREPLY=()
            if [ "$COMP_CWORD" -eq 1 ]; then
                words='\(verbs.joined(separator: " "))'
            else
                case $COMP_CWORD:$verb in
        \(indented(nouns, 12))
                    *)
                        case "$verb ${COMP_WORDS[2]}" in
        \(indented(rest, 20))
                        esac
                        ;;
                esac
            fi
            COMPREPLY=($(compgen -W "$words" -- "$word"))
            if [ -n "$directories" ]; then
                IFS=$'\\n'
                COMPREPLY+=($(compgen -d -- "$word"))
                # Adds the slash and quotes spaces. bash 3.2 on macOS does not have it.
                type compopt >/dev/null 2>&1 && compopt -o filenames 2>/dev/null
            fi
            return 0
        }
        complete -F _herd herd herdofmacs

        """
    }

    private func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    private func zsh() -> String {
        func described(_ rows: [(String, String)]) -> String {
            indented(rows.map { quoted("\($0.0):\($0.1.replacingOccurrences(of: ":", with: "\\:"))") }, 12)
        }
        let nouns = verbs.filter { !commands($0)[0].noun.isEmpty }.map { verb in
            "        3:\(verb)) offers=(\n\(described(commands(verb).map { ($0.noun, $0.summary) }))\n        ) ;;"
        }
        let rest = all.compactMap { command -> String? in
            let options = command.options.map { option -> String in
                guard !option.value.isEmpty else { return option.name }
                let action = option.choices.isEmpty ? " " : "(\(option.choices.joined(separator: " ")))"
                return "\(option.name)\(option.valueIsOptional ? "::" : ":")\(option.value):\(action)"
            }
            var operands: [String] = []
            if takesDirectory(command) { operands = [":directory:_directories"] }
            else if !values(command).isEmpty { operands = [":\(command.operands[0].trimmingCharacters(in: CharacterSet(charactersIn: "[]<>"))):(\(values(command).joined(separator: " ")))"] }
            guard !(options + operands).isEmpty else { return nil }
            let words = command.noun.isEmpty ? 1 : 2
            return "        \(pattern(command))) shift \(words) words; (( CURRENT -= \(words) )); _arguments \((options + operands).map(quoted).joined(separator: " ")) ;;"
        }
        return """
        #compdef herd herdofmacs
        # zsh completion for herd, made by `herd print completions zsh`.
        _herd() {
            local -a offers
            if (( CURRENT == 2 )); then
                offers=(
        \(described(verbs.map { ($0, commands($0).count > 1 ? Command.summaries[$0] ?? "" : commands($0)[0].summary) }))
                )
            fi
            case "$CURRENT:$words[2]" in
        \(nouns.joined(separator: "\n"))
            esac
            if (( $#offers )); then
                _describe 'herd' offers
                return
            fi
            case "$words[2] $words[3]" in
        \(rest.joined(separator: "\n"))
            esac
        }
        # zsh runs the file as the function when it finds it in fpath.
        if [ "$funcstack[1]" = "_herd" ]; then _herd "$@"; else compdef _herd herd herdofmacs; fi

        """
    }

    private func fish() -> String {
        func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'" }
        var lines: [String] = []
        func offer(_ condition: String, _ rest: String) { lines.append("complete -c $program -n \(quote(condition)) \(rest)") }
        for verb in verbs { offer("__herd_typed ''", "-a \(verb) -d \(quote(commands(verb).count > 1 ? Command.summaries[verb] ?? "" : commands(verb)[0].summary))") }
        for command in all {
            if !command.noun.isEmpty { offer("__herd_typed \(command.verb)", "-a \(command.noun) -d \(quote(command.summary))") }
            let condition = spellings(command).map { "__herd_command " + $0.map { "\"\($0)\"" }.joined(separator: " ") } ?? "__herd_verb \(command.verb) \(command.noun.isEmpty ? 1 : 2)"
            for option in command.options {
                let takes = option.value.isEmpty || option.valueIsOptional ? "" : " -x" + (option.choices.isEmpty ? "" : " -a \(quote(option.choices.joined(separator: " ")))")
                offer(condition, "-l \(option.name.dropFirst(2))\(takes)")
            }
            if !values(command).isEmpty { offer(condition, "-a \(quote(values(command).joined(separator: " ")))") }
            if takesDirectory(command) { offer(condition, "-a '(__fish_complete_directories)'") }
        }
        return """
        # fish completion for herd, made by `herd print completions fish`.
        # The complete words after the program, without the one being typed.
        function __herd_words
            set -l words (commandline -opc)
            set -e words[1]
            string join -- ' ' $words
        end
        function __herd_typed
            test "$(__herd_words)" = "$argv"
        end
        function __herd_command
            set -l words (string split -- ' ' "$(__herd_words)")
            contains -- "$words[1..2]" $argv
        end
        function __herd_verb
            set -l words (string split -- ' ' "$(__herd_words)")
            test "$words[1]" = "$argv[1]"; and test (count $words) -ge $argv[2]
        end
        for program in herd herdofmacs
            complete -c $program -f
        \(lines.map { "    " + $0 }.joined(separator: "\n"))
        end

        """
    }
}
