# Replika

Replika is a native macOS menu bar app that turns rough drafts and spoken instructions into messages you can paste into any chat. Ask it to write a note to your manager, polish a reply to a colleague, or make a text to a friend sound more natural. Replika copies the result to your clipboard so you can review it and send it yourself.

## Quick start

1. Open **Replika.app** and click the sparkles icon in the menu bar. **Control–Option–Command–Space** opens the same panel at your pointer.
2. Choose **Casual** or **Formal**, type a draft, and press **Return**. Use **Shift–Return** for a new line.
3. For voice input, choose **From instructions** to tell Replika what to write, or **Dictate text** to speak the message itself. Press **Done** or **Return** to process it. Press **Esc** to cancel dictation.
4. When the panel turns green, paste the result with **Command–V**. The top row opens the ten most recent messages. The circular arrow shows the original text or spoken instructions.

Click outside the panel or switch apps to close it. Right-click the menu bar icon to quit.

## Rewrite in place

- Enable **Apply corrections automatically** in **Settings → Input**. Then select text and press **Control–Option–Command–Space**. Animated sparkles appear while Replika processes the selection. Replika replaces editable selections and keeps the result in History. The shortcut preserves the clipboard. When there is no selection, it opens the panel above or below the text caret if its position is available. The shortcut works independently of the app list for interactive review.
- The same setting inserts a result at your original cursor position when you submit a draft from the panel with **Return**. The **Correct** button shows the result in the panel and copies it to the clipboard.
- Set the font size for drafts, results, and prompts in **Settings → Input**.
- Use **Allow Accessibility** in **Settings → Input** to give Replika permission to insert and replace text in other apps. If the original field or selection changes during processing, retrieve the result from History.

## Interactive review

Enable **Interactive review** in **Settings → Input** to review drafts as you type in Replika. Spelling uses the macOS dictionary. Click the small green correction above a red letter to replace it. For a one-letter swap, the green letter moves into the word and the old letter falls away without changing line spacing.

After a pause, Codex suggests improvements to phrasing, punctuation, and capitalization. Yellow waves underline the affected phrases. Hover near a wave to read the replacement and double-click to apply it. Interactive review is off by default. When enabled, it sends draft text to the configured Codex CLI as you type. Spelling checks run locally.

For Telegram and other apps, enable **Review in other apps** in **Settings → Input**, allow Accessibility, and use **Apps** to select where it can run. Open an app to add it to the list. Corrections appear over the affected text when its position is available. When an editor only provides its field bounds, a compact correction appears inside the field if there is room. Click the green correction to apply it. Spelling runs locally. Codex receives a changed draft after a typing pause, through the selected proxy when configured. Secure fields are skipped. External review has its own off switch.

**Locate letters on screen** is optional and requires macOS Screen Recording permission. When an enabled editor omits a character position, Replika can use Vision to locate it within the focused draft. It samples only the draft rectangle in the focused window. Images and OCR text stay in memory and are used only to place spelling marks.

## Language and prompts

Replika includes 68 interface languages. In **Settings → Language**, choose a language or select **Automatic** to follow your macOS preferences. Built-in prompts follow the interface language.

You can select a separate dictation language from the languages your Mac supports. macOS asks for microphone and speech recognition access when you first use dictation.

Edit the prompts for correction and composition separately in **Settings → Prompts**. Correction keeps the language of the draft unless your prompt asks for a translation.

With Codex selected, each prompt has its own **Model** and **Reasoning effort**. Opening the Prompts tab asks the configured Codex CLI for its current model catalog. The effort menu shows the levels the selected model supports. **Automatic** uses Codex's defaults. Use the refresh button to reload the list, then save your selections with the prompts.

## CLI setup

**OpenAI Codex CLI** is the default backend. Replika looks for `codex` in standard installation directories, in `PATH`, and inside ChatGPT.app. It uses your existing Codex sign-in. If you need to sign in, run `codex login` in Terminal. In **Settings → CLI**, you can provide a specific Codex executable path. Leave it blank for automatic detection.

**Custom** works with a non-interactive CLI or adapter for the backend of your choice:

- Enter the absolute path to an executable or script. It can start with `~`.
- Enter one argument per line. Replika passes each line as a single argument, including any spaces.
- The command reads the prompt and a JSON object containing the message from UTF-8 `stdin`. It writes the finished text to UTF-8 `stdout` and exits with status `0`. Write diagnostics to `stderr`.

Configure authentication, model, and reasoning effort in the custom command or its arguments. For commands that return JSON or take the prompt as an argument, use an adapter that reads standard input and prints the finished text. Replika runs the configured executable with your account's permissions.

[Codex non-interactive mode](https://learn.chatgpt.com/docs/non-interactive-mode)

## Proxy

In **Settings → Proxy**, add a profile, choose **HTTP**, **HTTPS**, or **SOCKS5**, and enter a server as `host:port`. Saving activates that profile. Use the profile menu to switch servers or turn proxy routing off.

HTTP and HTTPS proxies accept Basic authentication with a username and password, or a Bearer token entered in the **Key or password** field with the username blank. SOCKS5 supports an anonymous connection or username and password. Replika stores credentials in Keychain.

With a profile active, Replika's CLI processes can reach HTTPS services only through that proxy. macOS restricts them to a local relay, and the relay connects to the configured upstream server. If routing fails, Replika does not retry the request over a direct connection. This applies to rewriting, model discovery, and interactive suggestions run by Replika.

## Data

Replika stores history, prompts, and preferences locally. The configured CLI receives your typed draft or speech transcript. Dictation uses macOS speech recognition, with on-device recognition when the selected language supports it.

## Build and install

Requires macOS 14 or later and Xcode with Swift 6. To process messages, sign in to Codex CLI or configure your own command.

```sh
./Scripts/build.sh
mkdir -p "$HOME/Applications"
ditto "dist/Replika.app" "$HOME/Applications/Replika.app"
open "$HOME/Applications/Replika.app"
```

Use **Settings → General → Start at login** in Replika to turn automatic startup on or off. You can also register the installed app from Terminal:

```sh
"$HOME/Applications/Replika.app/Contents/MacOS/Replika" --enable-login-item
```

The build script validates the dictionaries in `Resources/Languages/`, generates the app icon, and signs the app locally.
