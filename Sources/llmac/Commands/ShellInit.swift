import ArgumentParser
import Foundation

struct ShellInit: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "shell-init",
        abstract: "Print shell helper functions.",
        discussion: """
            Add to your shell config:

              # zsh
              eval "$(llmac shell-init zsh)"

              # fish
              llmac shell-init fish | source

            Defines `ask` (answer a question, rendered with glow when present) and `cmd` (produce a
            shell command and load it into the prompt buffer without running it).
            """)

    enum Shell: String, ExpressibleByArgument, CaseIterable {
        case zsh, fish
    }

    @Argument(help: "Shell to emit helpers for.")
    var shell: Shell

    func run() async throws {
        TerminalOut.writeLine(shell == .zsh ? ShellInit.zsh : ShellInit.fish)
    }

    // The system prompts mirror the user's existing dotfile functions: they carry `uname -a` and
    // the locale so answers suit the actual machine, and ask for brevity.
    static let zsh = #"""
        ask() {
          if [ $# = 0 ]; then
            echo "usage: ask <some question>"
            return 1
          fi
          local formatter=cat
          if command -v glow >/dev/null 2>&1; then
            formatter=glow
          elif command -v md2term >/dev/null 2>&1; then
            formatter=md2term
          fi
          local system_prompt="We are on the command line for a system identified as \`$(uname -a)\` with locale \`$LANG\`. Answer the following question. Be brief and concise."
          llmac --no-stream -s "$system_prompt" -- "$*" | eval $formatter
        }

        cmd() {
          if [ $# = 0 ]; then
            echo "usage: cmd <some command description>"
            return 1
          fi
          local system_prompt="We are on the command line for a system identified as \`$(uname -a)\` with locale \`$LANG\` using shell \`$SHELL\`. Show me a command line command for the following. Output ONLY the raw shell command with no explanation, no markdown, and no code fences."
          # -x strips code fences, so the shell side no longer has to.
          local out
          out=$(llmac -x -s "$system_prompt" -- "$*") || return 1
          print -z "$out"
        }
        """#

    static let fish = #"""
        function ask
          if test (count $argv) -eq 0
            echo "usage: ask <some question>"
            return 1
          end
          set -l formatter cat
          if command -v glow >/dev/null 2>&1
            set formatter glow
          else if command -v md2term >/dev/null 2>&1
            set formatter md2term
          end
          set -l system_prompt "We are on the command line for a system identified as `"`"`(uname -a)`"`"` with locale `"`"`$LANG`"`"`. Answer the following question. Be brief and concise."
          llmac --no-stream -s "$system_prompt" -- "$argv" | $formatter
        end

        function cmd
          if test (count $argv) -eq 0
            echo "usage: cmd <some command description>"
            return 1
          end
          set -l system_prompt "We are on the command line for a system identified as `"`"`(uname -a)`"`"` with locale `"`"`$LANG`"`"` using shell fish. Show me a command line command for the following. Output ONLY the raw shell command with no explanation, no markdown, and no code fences."
          set -l out (llmac -x -s "$system_prompt" -- "$argv")
          or return 1
          commandline -r -- "$out"
        end
        """#
}
