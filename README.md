# PaperDesk 1.0.0

[中文使用说明](docs/usage.zh-CN.md) · [Example PDF](examples/reading-sample.pdf) · [Releases](https://github.com/childrenyancute-crypto/PaperDesk/releases) · [Feedback](https://github.com/childrenyancute-crypto/PaperDesk/issues/new?template=feedback.yml)

PaperDesk is a macOS PDF reader for formula-heavy papers in physics and mathematics. Select passages and box equations across pages, ask about them in your AI client, and jump from a saved answer back to the relevant passage.

You can also read, annotate, keep notes, and export annotated PDFs using PaperDesk on its own. The app keeps a local copy of your papers and reading history, and preserves the original PDF.

## Install PaperDesk 1.0.0

[Download for Apple silicon](https://github.com/childrenyancute-crypto/PaperDesk/releases/download/v1.0.0/PaperDesk-v1.0.0-macOS-arm64.zip) · [Release notes and SHA-256 checksum](https://github.com/childrenyancute-crypto/PaperDesk/releases/tag/v1.0.0)

Use a Mac with an M-series chip and macOS 14 or later. Unzip the download and move `PaperDesk.app` to Applications. The app uses an ad hoc signature and has no Apple notarization. macOS may block the downloaded app. You can also build it locally using the instructions below.

**Upgrading from 0.x?** In the old app, save any edits and choose **More → Back up library**. Pick a new empty folder outside your library. Quit PaperDesk and replace the app in Applications. Your library stays in place. Keep the backup if you might return to an older version.

Choose **More → Interface language** (更多 → 界面语言) for English or Chinese.

## What's new

- Preview notes with headings, tables and equations. Switch to **Edit** for the original text. The notes window asks about unsaved changes when you close it.
- Hover over a recognized equation or figure number in an answer to see the original. Click to jump, then return to your previous reading position. Scanned pages and ambiguous labels can remain unlinked.
- Follow references to public PDFs, set reading goals and continue discussions with a connected client. Review the sharing settings below before connecting.

## Try the example

1. Download the [example PDF](examples/reading-sample.pdf) and drag it into PaperDesk. Accept or edit the suggested project name and choose **Create project**. The PDF was made for the demo.
2. Turn on **Select formula** (框选公式). Box equation (1), `H |n> = E_n |n>`, on page 1. Go to page 2 and box equation (3), `U(t) = exp(-i H t / hbar)`. Turn off **Select formula** and highlight “For a time-independent Hamiltonian” on page 2. The **Focus** tab keeps the selections together as A, B, and C.
3. To save a PDF comment, use the annotation button beside a selection in **Focus**. To try a sourced AI answer, continue below.

### Ask about the equations

Keep PaperDesk open on the sample. In the project card at the top of **Focus**, click **Open in Terminal** (在终端打开), or **Prepare project** (准备项目) if the folder is still being set up. With a signed-in client installed, run `codex` or `opencode` in that Terminal window. PaperDesk writes a local MCP configuration for both clients in the paper's project folder.

For a client you configure manually, open **More → Connect MCP client** and copy the connection settings. Review the paper's **AI text scope** while setting up the connection. PaperDesk starts with **Full text** access. You can limit the current paper to **Current page** or **Selection only** for this run. Restarting PaperDesk restores **Full text** access.

> Use PaperDesk selections A, B, and C. How does the operator in B act on the state in A? Where does the time-independence assumption in C enter the derivation? Save the discussion with the three selections attached.

Open the discussion in **Reading** and click one of the selection labels beneath the question to jump back to the original spot. To try numbered citations inside the answer, set **AI text scope** to **Full text** for this synthetic sample and ask the client to cite the two pages. If PaperDesk shows no connection, check that the client is running from the paper's project folder and has loaded the local MCP connection.

After trying PaperDesk, tell us which step helped or where you got stuck. A sentence is enough to start. [Share feedback](https://github.com/childrenyancute-crypto/PaperDesk/issues/new?template=feedback.yml)

## Data and compatibility

- The library is stored in `~/Library/Application Support/PaperDesk/Library`. **More** includes annotated PDF export, Markdown and JSON exports, and a library backup.
- Your AI client can send the content it reads, including selected equation images, to its model provider. Handwritten notes have a separate sharing switch and start private.
- Library backups include the database, managed PDFs and saved selection files. Back up any custom files in `~/Documents/PaperDesk/Codex Projects` separately. To test a restore, open a **copy** of the backup with `/Applications/PaperDesk.app/Contents/MacOS/PaperDesk --library "/path/to/copy"` while the reader is closed.
- This release was tested on Apple silicon. The download is arm64 only.

## Development and license

To build the tagged source, use Swift 6 or later with Xcode or compatible Command Line Tools.

```sh
git clone --branch v1.0.0 https://github.com/childrenyancute-crypto/PaperDesk.git
cd PaperDesk
./scripts/package-app.sh
open dist/PaperDesk.app
```

Run `./scripts/test.sh` for local checks. With Xcode the script includes XCTest. With Command Line Tools alone it runs the standalone checks. Install Python 3 and Node.js for the client simulations. After packaging, run `./scripts/test.sh --packaged dist/PaperDesk.app` to check the signed application and bundled connector. See the [Chinese usage guide](docs/usage.zh-CN.md) for exports, notes, and additional client options.

PaperDesk is available under the [MIT License](LICENSE). The bundled SwiftMath code and fonts retain their [upstream license notices](Sources/SwiftMath/mathFonts.bundle).
