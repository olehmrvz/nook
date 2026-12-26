# Translate the selected text

Started 2026-12-26 on `main`, on top of v85 (35ed985).
State: released 2026-12-26 as v90 / Nook 1.90, together with a fix of the dictation (docs/DEVELOPMENT.md → Dictation) and of
the teleprompter's line. The downloaded files were checked: signed, notarized, version 1.90, the published SHA-256.

## Goal

1. Select a text in any app, press one shortcut, and the notch shows the translation.
2. It works both ways with the same shortcut: with Russian and German, a Russian text comes out in German and a German one in
   Russian.
3. The translation can be copied.
4. Nothing extra to pay: the provider and the model of the spoken translation (`spoken-translation.md`).

## Facts the design rests on

- Claude tells which language a text is in and translates it in one request. Nook detects nothing itself.
- Time with Sonnet 5.5 and low effort, a new `claude -p` for every text: the first words after 1.10 s, complete after 1.36 s
  (median), nine of ten within 1.95 s. A page: the first words after 1.1–1.2 s, complete after 4.0–4.5 s.
- A selected text is somebody's text, not a request. It can hold questions, orders and even tags, so it goes in as data.
- The CLI adds a block about the computer and the account that no option removes (`spoken-translation.md`). The spelling in the
  e-mail address bent the same name in the translation: with a rule on names in the prompt it no longer does.
- ⌘C pressed by Nook while the person still holds ⌥ is another command in the app.
- Carbon takes Esc without modifiers as a hot key (status 0).

## Decisions

- One shortcut for both directions, none until the person records one, refused when something in Nook has it.
- The pair comes from what is already set: Nook's own language and the first language of the spoken translation, else English
  or German. A text in the own language goes into the second one, any other text into the own.
- The pills in the drop ask for another language of the list. Every answer is kept until the next text, so going back is
  instant.
- A drop, not the panel: the panel would take the pointer's place and could take the keyboard from the app.
- The person asked for it, so it goes ahead of other drops and also shows over a game or an app in full screen. During a
  dictation, while the prompter presents and while the screens rest, the shortcut only beeps.
- The same shortcut with the same text or none closes the drop; so do Esc, the cross and copying. It stays 12 s and 1 s more
  for every 12 characters, 90 s at most, and never goes under the pointer.
- More than 20,000 characters are refused with a notice, not cut.
- No button that replaces the selection, and no copying by a second press: neither was asked for, and the first one can
  destroy a text.
- The measuring scripts are not in the repository. What they contained is below.

## How the prompt was measured

`SelectedText.instruction` is version 4. A fault was found by a rule for each text: words that must or must not appear, both
language codes in the tag, signs that must survive.

1. **Written texts:** 55, each twice. Mostly Russian ↔ German, also English ↔ German, English ↔ Spanish, English ↔
   Brazilian Portuguese and Ukrainian ↔ English: messages, formal letters, single words, questions that must not be answered,
   orders that must not be obeyed, code, links, Markdown, HTML, tables, emoji, texts in two languages, a third language
   (Ukrainian, English, Polish, Serbian), du and Sie, a closing tag inside the text, a long German offer and a long Russian
   message.
2. **A picked language:** 6 texts × 4 languages. The answer was always in the picked one.
3. **Single words:** 36 that look like a word of the other language (Termin, Konkurs, Magazin, рок, лист), five times each, and
   41 more words and expressions, three times each.

| Set | Version 1 | Version 2 | Version 3 | Version 4 |
| --- | --- | --- | --- | --- |
| Written texts (110) | 100 | 109 | 109 | 109 |

Version 4 differs from 3 in single words: `Termin` had come out as «термин».

Models on 8 texts: Haiku 5.5 has the first words after 0.75–1.08 s and the whole after 0.80–1.14 s, but translated an English
sentence into German instead of Russian. Opus 5.5 made no such mistake and took 1.4–4.4 s.

## Known limits

- A Russian name now and then comes out in its Ukrainian form («Сергей из Харькова» → "Serhij aus Charkiw", once in two).
- A word that exists in two languages can be read as the wrong one: "Brief" and "Block" alone as English in three to four of
  five, "Gift" in one of five. In a sentence it does not happen.
- Some single words get a weak second meaning: Akademiker «академик, человек с высшим образованием», Tablett «поднос,
  планшет», sympathisch «симпатичный».
- Now and then Claude adds a remark after the tag. The app does not show it.
- An app that tells Accessibility nothing about its selection gets ⌘C from Nook. When it does not answer to that either, the
  drop asks to select a text.

## Checked

- The real `SelectedText` in a scratch program: 15 kinds of answers (in pieces, without tags, cut off, tags inside the text),
  picking languages and going back, the shortcut stored and refused, the height of the drop for a short, a long and a very
  long text.
- Six texts through the whole code with Claude: the first words after 0.84–1.00 s, complete after 1.09–1.31 s. An order inside
  a text was translated, not obeyed.
- Settings (Translation, General) and the drop in Russian, English, German and Ukrainian, drawn with Nook's own views: waiting,
  the answer, a failure, a text from right to left, a long text that scrolls.
- The installed build: one copy runs, signed, without the variables of the shell. Its idle load is the old periodic scans;
  the translation adds nothing until the shortcut is pressed.

## Not checked

- The drop in the running app: the Mac was locked, and Nook then only beeps. `Nook --show translate:<text>` shows it.
- The user's own shortcut in the apps they use, Esc while the drop is shown, a real Claude API key, CLI versions other than
  2.1.352.

Next: the user tries the shortcut, and a dictation during which a real notification comes in; fix what they report.
