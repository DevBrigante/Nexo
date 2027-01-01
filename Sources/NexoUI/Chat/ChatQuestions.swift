extension DialogContent {
    /// Before a message goes back to the field and all that came after it leaves the conversation. `chats` are the ones that
    /// were created after it.
    static func chatEdit(chats: Int) -> DialogContent {
        var content = DialogContent(
            title: "Editar a partir desta mensagem?",
            text: "Ela volta para o campo, e o que veio depois sai da conversa. Não dá para desfazer.",
            buttons: [Button(title: "Cancelar"), Button(title: ChatTexts.editFromHere, style: .primary)]
        )
        content.paragraphs = [.support("Os arquivos não voltam atrás: ficam como estão agora.")]
        if chats > 0 {
            content.paragraphs.append(.support(
                chats == 1 ? "O chat criado depois continua na lista." : "Os \(chats) chats criados depois continuam na lista."
            ))
        }
        return content
    }
}
