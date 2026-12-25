/// The tasks of `xcmutate agent-guide --task`: looking one up, and the list that the help and the errors print.
/// The texts are in `AgentTasks` (generated from docs/agent-tasks.md).
public enum AgentTaskIndex {
    /// The task with this name; nil for an unknown one. The name is matched exactly.
    public static func task(named name: String) -> AgentTasks.Task? {
        AgentTasks.all.first { $0.name == name }
    }

    /// One line per task: its name and summary.
    public static var list: String {
        AgentTasks.all.map { "  \($0.name.padding(toLength: 8, withPad: " ", startingAt: 0)) \($0.summary)" }.joined(separator: "\n")
    }
}
