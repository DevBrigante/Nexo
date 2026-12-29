@testable import NexoProtocol
@testable import NexoUI
import Testing

private let commit = "aef1b28" + String(repeating: "0", count: 33)

private func draft(_ name: String = "", project: String = "/casa/dev/nexo") -> WorktreeDraft {
    var draft = WorktreeDraft(project: project, home: "/casa", base: .branch("main"))
    draft.rename(to: name)
    return draft
}

@Suite struct WorktreeDraftTests {
    // MARK: What is filled in

    @Test func `the folder follows the name until the person writes another`() {
        var draft = draft()
        #expect(draft.shownFolder == "~/worktrees/nexo" && draft.newPlan == nil)
        draft.rename(to: "feat/exportar")
        #expect(draft.shownFolder == "~/worktrees/nexo/exportar")
        #expect(draft.newPlan == WorktreePlan(
            project: "/casa/dev/nexo", start: .new(branch: "feat/exportar", from: .branch("main")),
            folder: "/casa/worktrees/nexo/exportar"
        ))
        // The field of the name is empty for a moment while the person writes another one.
        draft.rename(to: " ")
        #expect(draft.shownFolder == "~/worktrees/nexo/exportar" && draft.isNameBlank && draft.newPlan == nil)

        draft.writeFolder("~/outra/")
        draft.rename(to: "feat/busca")
        #expect(draft.shownFolder == "~/outra/" && draft.newPlan?.folder == "/casa/outra")
        // Whoever chooses a folder says where the new one goes, and not its name.
        draft.choose(parent: "/Volumes/disco/")
        #expect(draft.shownFolder == "/Volumes/disco/busca" && draft.newPlan?.folder == "/Volumes/disco/busca")
        draft.choose(parent: "/")
        #expect(draft.shownFolder == "/busca")
    }

    @Test(arguments: ["/", "/dev/\u{202E}"])
    func `a project without a name to show leaves no empty place in the folder`(project: String) {
        #expect(draft(project: project).shownFolder == "~/worktrees")
        #expect(draft("feat/a", project: project).newPlan?.folder == "/casa/worktrees/a")
    }

    @Test(arguments: [
        ("~", "/casa"), ("~/a", "/casa/a"), ("/", "/"), ("/a//", "/a"), ("~eu/a", "~eu/a"), ("a/b", "a/b"), ("", ""),
    ])
    func `a written folder goes to the service as it was written, but for the home folder`(text: String, folder: String) {
        var draft = draft("feat/a")
        draft.writeFolder(text)
        #expect(draft.shownFolder == text && draft.newPlan?.folder == folder)
    }

    @Test func `a taken folder gives way to the whole name of the branch, and only one the app suggested`() throws {
        var draft = draft("feat/exportar")
        #expect(draft.avoidFolder(of: try #require(draft.newPlan)))
        #expect(draft.shownFolder == "~/worktrees/nexo/feat-exportar")
        // There is no third one to suggest.
        #expect(!draft.avoidFolder(of: try #require(draft.newPlan)))
        // The other branch with this end finds the same folder taken.
        draft.rename(to: "fix/exportar")
        #expect(draft.shownFolder == "~/worktrees/nexo/fix-exportar")
        draft.rename(to: "exportar")
        #expect(!draft.avoidFolder(of: try #require(draft.newPlan)))

        draft.writeFolder("/a")
        #expect(!draft.avoidFolder(of: try #require(draft.newPlan)) && draft.shownFolder == "/a")
    }

    @Test func `an accent written in two parts is the same letter`() {
        let draft = draft("feat/a\u{301}rea")
        // Swift takes both forms for the same text, and Git does not.
        #expect(Array(draft.name.unicodeScalars) == Array("feat/\u{E1}rea".unicodeScalars))
    }

    @Test func `an existing branch has a plan of its own`() {
        var draft = draft("feat/a")
        #expect(draft.existingPlan == nil)
        draft.existing = "fix/b"
        #expect(draft.existingPlan == WorktreePlan(
            project: "/casa/dev/nexo", start: .existing(branch: "fix/b"), folder: "/casa/worktrees/nexo/b"
        ))
        #expect(draft.existingPlan?.origin == nil && draft.newPlan?.origin == "main")
        draft.base = .commit(commit)
        #expect(draft.newPlan?.origin == "aef1b28")
    }

    // MARK: What went wrong

    @Test(arguments: [
        (.blankName, .branch, "Dê um nome à nova branch."),
        (.invalidName, .branch, "Use um nome válido, como feat/exportar."),
        (.branchExists, .branch, "Já existe uma branch com esse nome."),
        (.branchInUse(folder: "/a"), .branch, "Já existe uma branch com esse nome."),
        (.nameConflict(branch: "fe\u{202E}at"), .branch, "O nome entra em conflito com a branch feat."),
        (.branchMissing, .base, "Essa branch não existe mais."),
        (.folderInvalid, .folder, "Escolha uma pasta vazia ou um caminho novo."),
        (.folderOccupied, .folder, "Escolha uma pasta vazia ou um caminho novo."),
        (.folderDenied, .folder, "Selecione uma pasta a que você tenha acesso."),
    ] as [(WorktreeProblem, WorktreeField, String)])
    func `a field says what is wrong with it`(problem: WorktreeProblem, field: WorktreeField, text: String) {
        let found = FieldProblem(problem)
        #expect(found?.field == field && found?.text == text)
    }

    @MainActor
    @Test(arguments: [
        (.gitBusy, "Git ocupado", "Outra operação está usando este repositório.",
         "Aguarde a conclusão antes de tentar novamente.", ["Voltar", "Rever destino"]),
        (.noSpace, "Espaço insuficiente", "A cópia não terminou. A origem foi preservada.",
         "Confira a pasta parcial antes de tentar novamente.", ["Voltar", "Rever arquivos"]),
        (.folderOccupied, "Pasta de destino ocupada", "~/a",
         "A pasta já contém arquivos. Escolha outro caminho para continuar sem sobrescrevê-los.", ["Voltar", "Escolher pasta…"]),
        (.folderInvalid, "A worktree não foi criada", "Escolha uma pasta vazia ou um caminho novo.", "",
         ["Voltar", "Escolher pasta…"]),
        (.folderDenied, "A worktree não foi criada", "Selecione uma pasta a que você tenha acesso.", "",
         ["Voltar", "Escolher pasta…"]),
        (.needsPrograms, "A worktree não foi criada",
         "Este projeto usa programas do Git, como o LFS. Crie a worktree pelo terminal.", "", ["Voltar"]),
        (.conditionalSettings, "A worktree não foi criada",
         "A configuração do repositório muda conforme a pasta. Crie a worktree pelo terminal.", "", ["Voltar"]),
        (.filesMissing, "A worktree não foi criada",
         "Faltam arquivos do repositório neste Mac. Crie a worktree pelo terminal.", "", ["Voltar"]),
        (.denied, "A worktree não foi criada", "O macOS recusou a alteração da pasta de destino.", "",
         ["Voltar", "Rever destino"]),
        (.tooSlow, "A worktree não foi criada", "Confira a pasta de destino antes de tentar novamente.", "",
         ["Voltar", "Rever destino"]),
        (.interrupted, "A worktree não foi criada", "Confira a pasta de destino antes de tentar novamente.", "",
         ["Voltar", "Rever destino"]),
        (.other, "A worktree não foi criada", "Confira a pasta de destino antes de tentar novamente.", "",
         ["Voltar", "Rever destino"]),
    ] as [(WorktreeProblem, String, String, String, [String])])
    func `a question tells of what no field can put right`(
        problem: WorktreeProblem, title: String, text: String, secondary: String, buttons: [String]
    ) {
        let content = DialogContent.notCreated(problem, folder: "/casa/a", home: "/casa", leavesWorktree: true)
        #expect(content.title == title && content.text == text && content.secondary == secondary)
        #expect(content.buttons.map(\.title) == buttons)
    }

    // MARK: Where a branch is

    @Test func `the list of the branches says where each one is`() {
        func worktree(_ creation: Worktree.Creation = .done) -> Worktree {
            Worktree(path: "/wt/a", branch: "a", commit: commit, creation: creation)
        }
        for (place, text) in [
            (.free, "Disponível"),
            (.area(worktree(), terminals: 0), "Já aberta  ·  Ir para a área"),
            (.area(worktree(), terminals: 1), "Em uso  ·  1 terminal"),
            (.area(worktree(), terminals: 2), "Em uso  ·  2 terminais"),
            (.elsewhere(nil, folder: "/wt/a"), "Já aberta em outra pasta"),
            (.elsewhere(worktree(.underway), folder: "/wt/a"), "Preparando…"),
            (.elsewhere(worktree(.unfinished), folder: "/wt/a"), "Criação interrompida"),
            (.unknown, "Em uso  ·  Pasta não identificada"),
        ] as [(BranchPlace, String)] {
            #expect(WorktreePresentation.subtitle(of: place) == text)
        }
    }
}
