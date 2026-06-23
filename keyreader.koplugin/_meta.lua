local _ = require("gettext")
return {
    name = "keyreader",
    fullname = _("Keyreader — physical keyboard kit"),
    description = _([[Five things that turn an external keyboard into a first-class KOReader input device:

• Key remap — Vim-ish shortcuts for menu, paging, ToC, search, bookmarks, …
• Command palette — fuzzy-search over the entire upper menu (default: P).
• Word search — fuzzy picker over visible page words → dictionary (default: D).
• Visel — vim-style visual sentence/word selection on EPUB, with highlight / copy / dict (default: Shift+V).
• Menupage — . / , page through Menu and TouchMenu; ☜ + thick underline on the focused item.]]),
    author = "Jakub",
    version = "0.1",
}
