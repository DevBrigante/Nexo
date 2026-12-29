/// The start of a script that stands for Git. After it, `$1` is the command, whatever settings and folder come before.
public let skipGitSettings = #"while [ "$1" = -C ] || [ "$1" = -c ]; do shift 2; done"#
