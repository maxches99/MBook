# Third-party notices

MBook's own code is under the MIT licence ([LICENSE](LICENSE)). The data files below
are bundled with the app and keep their original licences.

| What | Where | Source | Licence |
|---|---|---|---|
| Hyphenation patterns (de, en-us, es, fr, it, ru, uk) | `Packages/MBookKit/Sources/MBookTypeset/Resources/Hyphenation` | [hyph-utf8 / tex-hyphen](https://github.com/hyphenation/tex-hyphen) | MIT, LPPL — per file, see [LICENSES.txt](Packages/MBookKit/Sources/MBookTypeset/Resources/Hyphenation/LICENSES.txt) |
| Word frequency lists (de, en, es, fr, it, pt, ru) | `Packages/MBookKit/Sources/MBookReader/Resources/WordFrequency` | [FrequencyWords](https://github.com/hermitdave/FrequencyWords) by Hermit Dave, from OpenSubtitles data | [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/), see [LICENSE.txt](Packages/MBookKit/Sources/MBookReader/Resources/WordFrequency/LICENSE.txt) |
| Fonts for the easy-reading preset (not in the repository) | `Packages/MBookKit/Sources/MBookTypeset/Resources/Fonts` | Google Fonts | SIL OFL 1.1 only, licence text kept next to each font — see [FONTS.txt](Packages/MBookKit/Sources/MBookTypeset/Resources/Fonts/FONTS.txt) |

`libarchive` (BSD 2-Clause) is not bundled: MBook links the copy that ships with the OS.
