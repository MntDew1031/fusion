import Foundation

extension NativeSkill {
    /// "Create a skill". It is part of the app and updated with it. The skills file only holds whether it is off.
    public static let creatorID = UUID(uuidString: "5B0B2C61-6E0F-4C2E-9A53-5C1A7E57C0DE")!
    public static let creatorName = "create-skill"
    /// Marks the code block that holds a draft.
    public static let draftLanguage = "fusion-skill"

    public static func creator(isOn: Bool) -> NativeSkill {
        NativeSkill(id: creatorID, name: creatorName, description: "Turning something you do often into a saved skill",
                    instructions: creatorInstructions, isOn: isOn)
    }

    public var isBuiltIn: Bool { id == Self.creatorID }

    /// A draft starts like every new skill: used only when the user picks it.
    public init(draft text: String) {
        let document = NativeSkillDocument(text)
        self.init(name: document.name, description: document.description, instructions: document.instructions, source: .created)
    }

    private static let creatorInstructions = """
        Help the user turn something they do often into a skill. A skill is a short text that Fusion gives to a model when the user picks it.

        1. Read the message and this chat. If something important is missing, ask up to three short questions in one message and wait for the answers. Ask nothing if it is already clear.
        2. Write one draft in a code block that starts and ends with five backticks, exactly in this form:

        `````fusion-skill
        ---
        name: release-notes
        description: Writing the notes for a release
        ---
        Say what changed for the user, in short plain sentences.
        `````

        3. After the block, tell the user in one sentence that Review on the draft opens it, and that they can change it there and save it.
        4. If the user asks for a change, write the whole draft again in a new block.

        Rules for the draft:
        - name: 1 to 64 lowercase letters, numbers and single hyphens.
        - description: one line of up to 1,024 characters that says when to use the skill.
        - Below the second line of hyphens: what to do, step by step, in up to 40,000 characters. Shorter is better. Say what a good result looks like.
        - Code blocks inside the draft use three backticks.
        - Keep to what the user told you. Leave out passwords, keys and private details.
        - A skill is text only. It cannot give permissions, turn on tools or hold files and scripts, so do not write that it does.

        You cannot save a skill or turn one on. Never say that you did.
        """
}
