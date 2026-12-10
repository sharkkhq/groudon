# Calculator — Clean-Room Functionality Specification

> **Reference baseline:** elementary OS 8/9 Calculator (`io.elementary.calculator`).
> **Scope:** Complete behavioral specification for the math engine, inline expression editor, Extended (scientific) mode, memory/grand-total registers, history UI, localization, error recovery, and keyboard bindings.
> **Clean-room note:** Where upstream has documented quirks or unhandled edge cases (e.g., unary negation before constants/groups, IEEE-754 `inf`/`nan` pass-through, or missing shortcuts like `=` / `Ctrl+E` / `Ctrl+H`), this specification records both the exact upstream behavior and the explicit clean-room requirement.

---

## 1. Overview & Design Philosophy

Calculator is a compact, single-purpose desktop utility for everyday arithmetic and lightweight scientific calculations. Its interaction model differs deliberately from pocket-calculator state machines:

- **Inline editable expression model:** The display is a standard right-aligned single-line text entry containing a complete mathematical expression (e.g., `sqrt(5^2 - 4^2)` or `(12 + 8) × 3`). Users can move the caret, select ranges, edit anywhere, and copy/paste freely before pressing `=` / `Enter`.
- **Two-tier complexity:** A compact **Basic** 4×6 keypad covers everyday arithmetic, percentages, and `ANS`. An optional **Extended** 4×6 drawer slides out to the right for grouping, exponents, roots, logarithms, trigonometry (radians), constants, memory registers, and grand total.
- **Per-window independence:** Multiple Calculator windows may be open simultaneously. Each window maintains its own expression entry, calculation history, and memory register.
- **No mode sprawl:** There is no Programmer/Base-N mode, Financial mode, Unit Converter, Graphing mode, or Degree/Radian switch.

---

## 2. Window Architecture, Layout & Persistence

### 2.1 Window Chrome & Multi-Window Behavior
- **Window title:** `Calculator` (title bar displays a flat header bar with empty visible title widget and standard window controls).
- **Resizability:** Non-resizable by the user; window width automatically expands and contracts when toggling the Extended keypad drawer.
- **Multi-window:** Launching the app again opens an independent window (`SingleMainWindow = false`).
- **Theme & branding:** Dynamically follows system Light/Dark preference; primary brand accent is Mint 500 (`#28bca3`).

### 2.2 Header Bar Controls
Packed at the trailing (right) end of the header bar, ordered left-to-right:
1. **History button** (recent/history icon, tooltip: `"History"`):
   - Starts **disabled** (`sensitive = false`).
   - Becomes **enabled** after the first calculation is added to history.
   - Returns to **disabled** when history is cleared.
2. **Extended Mode toggle button** (trailing sidebar icon):
   - Toggles the right-hand Extended keypad drawer.
   - Tooltip updates dynamically: `"Show extended functionality"` when collapsed, `"Hide extended functionality"` when expanded.

### 2.3 Warning InfoBar
- Positioned directly above the keypad area, spanning the full window width.
- Warning style, no close button, hidden (`revealed = false`) by default.
- Reveals with a single-line plain-English error message when evaluation (or an evaluating memory action) fails.
- Automatically hides whenever:
  - The entry text changes (any edit, insertion, deletion, or paste),
  - Entry is cleared (`C` / `Escape`), or
  - Evaluation succeeds (including pressing `=` on an empty entry).

### 2.4 Keypad Layout Geometry
- **Button sizing:** Uniform keypad cells (`65 × 43` logical px minimum), `6` px column and row spacing, `6` px outer margin, homogeneous row heights.
- **Icon buttons:** The Backspace key (`edit-clear-symbolic`) renders with the same raised button chrome (background, border, shadow) as surrounding text buttons rather than as a flat toolbar icon button.

#### Basic Grid (4 columns × 6 rows)
| Row | Col 0 | Col 1 | Col 2 | Col 3 |
| :---: | :---: | :---: | :---: | :---: |
| **0** | *(Expression Entry — spans cols 0–3, right-aligned, H2 font)* | | | |
| **1** | `C` *(destructive)* | `⌫` *(Backspace icon)* | `%` | `÷` *(H3)* |
| **2** | `7` | `8` | `9` | `×` *(H3)* |
| **3** | `4` | `5` | `6` | `−` *(H3)* |
| **4** | `1` | `2` | `3` | `+` *(H3)* |
| **5** | `0` | `.` *(locale radix)* | `ANS` *(disabled initially)* | `=` *(H2, suggested)* |

#### Extended Grid (4 columns × 6 rows, `6` px start margin, revealed to the right of Basic Grid)
| Row | Col 0 | Col 1 | Col 2 | Col 3 |
| :---: | :---: | :---: | :---: | :---: |
| **0** | `MS` | `(` | `)` | `log₁₀` |
| **1** | `MR` *(disabled initially)* | `xʸ` | `√` | `ln` |
| **2** | `M+` | `sin` | `sinh` | `sin⁻¹` |
| **3** | `M−` | `cos` | `cosh` | `cos⁻¹` |
| **4** | `MC` *(disabled initially)* | `tan` | `tanh` | `tan⁻¹` |
| **5** | `GT` *(disabled initially)* | `π` | `e` | `x⁻¹` |

### 2.5 State Persistence
| State | Persisted? | Scope & Rules |
| :--- | :---: | :--- |
| `extended-shown` (`bool`, default `false`) | Yes | Restored on window creation and written when toggled. Other open windows do not auto-toggle when one window changes it. |
| `entry-content` (`string`, default `""`) | Conditionally | Persisted **only** for the first opened window (when 0 windows exist at creation) AND **only** if system privacy settings permit remembering recent activity/files. |
| `decimal-places` (`int`, default `5`) | Stored (legacy) | Read from settings on startup; **upstream ignores this value** during formatting and always formats up to 9 fractional digits (see §4.8). |
| History list | No | In-memory, per-window; lost when the window closes. |
| Memory register (`memory_value`) | No | In-memory, per-window; initialized to `0.0`. |

---

## 3. Expression Entry & Editing Model

### 3.1 Inline Editable Entry & Focus Invariant
- The entry is a right-aligned (`xalign = 1`) single-line text input that starts focused when the window opens.
- **Caret & selection freedom:** Users can click anywhere in the expression, drag-select substrings, or navigate with keyboard arrows, `Home`/`End`, and word-jump shortcuts to insert, replace, or delete text at any position.
- **Focus restoration:** Clicking any keypad button, toggling Extended mode, clearing, evaluating, or inserting from History always returns keyboard focus to the entry and explicitly places the caret at the updated character position (measured in Unicode codepoints/graphemes, never raw UTF-8 byte offsets, because `×`, `÷`, `−`, `π`, `√` are multi-byte).

### 3.2 Token Insertion & Selection Replacement
Keypad buttons fall into three editing behaviors:

1. **Standard insertion (`0`–`9`, locale radix, `+`, `-`, `×`, `÷`, `%`, `(`, `)`, `^`, `π`, `e`, `MR`):**
   - If a text range `[start, end)` is selected, the selection is deleted first and the token is inserted at `start`.
   - Otherwise, the token is inserted at the current caret index.
   - Caret moves to `insertion_index + char_count(token)`.
   - Note: Clicking the `−` button inserts ASCII `"-"` (though the button face displays `" − "`); clicking `×` and `÷` inserts Unicode `"×"` and `"÷"`.

2. **Function insertion / selection wrapping (`√`, `sin`, `cos`, `tan`, `sinh`, `cosh`, `tanh`, `sin⁻¹`→`asin`, `cos⁻¹`→`acos`, `tan⁻¹`→`atan`, `log₁₀`→`log`, `ln`):**
   - **When text is selected `[start, end)`:** Replaces the selection with `<fn>(<selected_text>)` (e.g., selecting `2+3` and clicking `sin` yields `sin(2+3)`), placing the caret immediately after the closing `)`.
   - **When no text is selected:** Inserts the bare function token `<fn>` (no automatic parentheses) at the caret position, moving the caret immediately after `<fn>`.

3. **Whole-expression transformation (`x⁻¹` Reciprocal):**
   - Ignores caret/selection; replaces the entire entry text `T` with `1/(T)` and immediately invokes Evaluate (`=`).

### 3.3 Live Character Normalization (Typing Hook)
When a user types a single character into the entry:
| Typed Character | Normalized Entry Character |
| :---: | :---: |
| `.` or `,` | Active locale radix character (`RADIXCHAR`, e.g., `.` in `en_US`, `,` in `de_DE`) |
| `*` | `×` (U+00D7) |
| `/` | `÷` (U+00F7) |
| `-` | `-` (ASCII hyphen-minus, unchanged) |

- Multi-character paste (`Ctrl+V`) splices clipboard text directly into `[selection_start, selection_end)` without altering characters; the scanner accepts both ASCII (`*`, `/`, `-`) and typographic (`×`, `÷`, `−`) operators.

### 3.4 Trailing Operator & Decimal Point Policy
Because the entry is a general-purpose inline expression editor:
- **No auto-replacing trailing operators:** Pressing `+` followed by `×` inserts `+×` verbatim; it does **not** automatically overwrite `+`. This allows expressions like `5 × -2` or `3^-0.5` to be typed naturally without fighting an auto-replacer.
- **No input-time decimal point blocking:** Typing multiple decimal separators (e.g., `1.2.3`) is not blocked during typing.
  - *Upstream consequence:* During scanning, `1.2.3` tokenizes as `NUMBER(1.2)` followed by `NULL_NUMBER(.3)` → `NUMBER(0.3)`, and implicit multiplication inserts `*`, silently evaluating `1.2.3` as `1.2 × 0.3 = 0.36`.
  - *Clean-room requirement:* Reject malformed multi-decimal numeric literals (e.g., `1.2.3` or a standalone `.` with no digits) as a syntax error (`"Invalid number format."`) instead of silently splitting them into implicit multiplication.

### 3.5 Evaluation Lifecycle, Continuing vs. Starting Fresh, `ANS`, and Undo
When **Evaluate** (`=` button or `Enter`/`KP_Enter`) is triggered:
1. If entry is empty (`""`): hides any error InfoBar, keeps focus at position `0`, does nothing else.
2. Otherwise, passes the entry string to the evaluation engine:
   - **On error:** Displays the error message in the Warning InfoBar, leaves the expression intact in the entry, keeps the caret at its prior position, and does **not** add a history entry.
   - **On success:**
     - If `formatted_output != current_entry_text`:
       - Appends `(current_entry_text, formatted_output)` to the per-window `history` list.
       - If the History dialog/popover is currently open, live-prepends the new item to its top.
       - Replaces the entry text with `formatted_output` and places the caret at the end (no selection).
       - Enables `History`, `ANS`, and `GT` buttons.
       - Hides the Warning InfoBar.
     - If `formatted_output == current_entry_text` (e.g., pressing `=` on a plain number like `42`): suppresses duplicate history recording and leaves the entry unchanged.

**Continuing from previous result vs. starting fresh:**
- Because evaluation replaces the entry with the formatted result and leaves the caret unselected at the end:
  - **Chaining with an operator** (e.g., pressing `+` then `5` after result `42`) appends directly to the result (`42+5`), continuing seamlessly.
  - **Typing a digit** after evaluation (e.g., pressing `7` after result `42`) **appends** to the displayed result (`427`) rather than clearing it (exact upstream behavior). To begin a fresh expression, the user presses `C` / `Escape`, uses `Ctrl+A` then types, or deletes the text.
- **`ANS` button:**
  - Disabled until at least one calculation exists in `history`; disabled again if history is cleared.
  - Inserts the `output` string of the most recent history item at the caret position.
  - *Clean-room refinement:* If text is currently selected when `ANS` is clicked, delete the selection before inserting (matching standard `ACTION_INSERT` behavior; upstream inserts without deleting selection).
- **Undo (`Ctrl+Z`):**
  - Pops the most recent entry from `history` and replaces the entry text with that entry's original `expression`, allowing the user to immediately edit and re-evaluate the prior calculation.
  - *Clean-room refinement:* When Undo pops the final remaining item from `history`, also update `History`, `ANS`, and `GT` button sensitivity to disabled and sync any open history UI.
- **Backspace (`⌫` button) vs. Keyboard Backspace/Delete:**
  - Clicking the on-screen `⌫` button deletes the single Unicode character immediately preceding the caret and moves the caret left by 1 (clamped to `>= 0`). *Clean-room refinement:* If a text range is selected, delete the selection instead of a single character.
  - Keyboard `Backspace` / `Delete` perform standard entry deletion (selected range, or previous/next character).
- **Clear (`C` button / `Escape`):**
  - Empties the entry text, resets caret to `0`, hides the error InfoBar, and focuses the entry. Does **not** affect history or memory.

---

## 4. Evaluation Engine Semantics

The evaluation pipeline consists of four deterministic stages: **Preprocessing → Lexical Scanning → Shunting-Yard (Infix to RPN) → Postfix Evaluation & Formatting**.

### 4.1 Preprocessing & Locale Handling
- Active locale provides two symbols:
  - `decimal_symbol` (`RADIXCHAR`, e.g., `"."` in `en_US`, `","` in `de_DE`/`fr_FR`).
  - `separator_symbol` (`THOUSEP`, e.g., `","` in `en_US`, `"."` in `de_DE`, `" "` in `fr_FR`, `""` in `C`).
- Before scanning:
  1. Remove all ASCII space characters (`" "`).
  2. If `separator_symbol` is non-empty, remove all occurrences of `separator_symbol`. (In locales where `separator_symbol` is a space or NBSP, all grouping spaces are stripped.)
- *Note:* Because spaces are stripped globally before tokenization, whitespace is never required between tokens (`2+2` and `2 + 2` are identical).

### 4.2 Lexical Grammar & Tokenization
Scanning proceeds left-to-right over Unicode codepoints:

1. **Numbers (`NUMBER` and `NULL_NUMBER`):**
   - Leading-radix literal (`NULL_NUMBER`): `decimal_symbol` followed by digits (e.g., `.5`, `.13`). Normalized immediately by prepending `"0"` → `NUMBER("0.5")`.
   - Standard numeric literal (`NUMBER`): one or more ASCII digits (`0`–`9`), optionally followed by `decimal_symbol` and zero or more ASCII digits.
   - Internal representation replaces `decimal_symbol` with ASCII `"."`.
   - *Clean-room validation:* A bare `decimal_symbol` with no digits on either side (e.g., `"."`) or a digit sequence containing multiple radix characters (e.g., `"1.2.3"`) MUST raise a syntax error.
2. **Single-character operators (`OPERATOR`):**
   - `+`, `-`, `−` (U+2212), `*`, `×` (U+00D7), `/`, `÷` (U+00F7), `^`, `%`.
3. **Single-character function (`FUNCTION`):**
   - `√` (U+221A).
4. **Single-character constant (`CONSTANT`):**
   - `π` (U+03C0).
5. **Parentheses:**
   - `(` → `P_LEFT`; `)` → `P_RIGHT`.
6. **Alphabetic identifiers (`ALPHA`):**
   - Maximal contiguous sequence of Unicode alphabetic characters (`isalpha`).
   - Resolved **case-sensitively** in exact priority order:
     1. **Operator:** `mod`, `E`
     2. **Function:** `sin`, `cos`, `tan`, `sinh`, `cosh`, `tanh`, `log`, `ln`, `exp`, `sqrt`, `asin`, `acos`, `atan`
     3. **Constant:** `pi`, `e`
     4. **Otherwise:** Lexical error → `"'<identifier>' is invalid."`
   - *Consequence of maximal-munch `isalpha`:* `2pi` and `14E-2` tokenize cleanly because digits terminate before letters, whereas adjacent letters without a separator or parenthesis (like `sinpi` or `epi`) scan as a single invalid identifier.
7. **Unrecognized characters:**
   - Any other character (e.g., `@`, `$`, `=`, `!`) raises a lexical error → `"'<char>' is unknown."`

### 4.3 Unary Negation (`-` / `−`)
A minus token (`-` or `−`) is classified as **unary negation** (rather than binary subtraction) if and only if it appears:
- At the very start of the expression (`last_token == null`), OR
- Immediately after any `OPERATOR` **except `%`** (so `5 × -2`, `3456^-0.5`, `14E-2`, `-.2 - -.2` negate the right operand, whereas `10% - 5` is binary subtraction), OR
- Immediately after a `FUNCTION` token (e.g., `√-1`), OR
- Immediately after `(` (`P_LEFT`, e.g., `(-1)`, `sin(-pi)`).

**Precedence & edge-case behavior:**
- **Upstream behavior:** Unary minus sets a scanner flag that multiplies the next `NUMBER` token by `-1` directly during lexical scanning.
  - Because the sign is fused into the literal *before* operator precedence is resolved, `-.25^2` evaluates as `(-0.25)^2 = 0.0625` (verified by upstream test suite), `3456^-0.5` evaluates as `3456^(-0.5)`, and `14E-2` evaluates as `14 × 10^(-2) = 0.14`.
  - **Upstream defect on non-number primaries:** When unary minus precedes a `CONSTANT` (`-pi`, `-e`), `FUNCTION` (`-sin(1)`), or `P_LEFT` (`-(2+3)`), upstream fails to negate the non-number token (leaving `next_number_negative` dangling; e.g., `-pi` evaluates as `+3.141592654`, and `-(2+3)` leaks negation onto `2`, yielding `1`).
- **Clean-room requirement:**
  - Preserve tested literal-negation compatibility (`-.25^2 == 0.0625`, `3456^-0.5 == 1/sqrt(3456)`, `14E-2 == 0.14`, `5 × -2 == -10`, `-.2 - -.2 == 0`).
  - Properly support unary negation before constants, functions, and parenthesized groups (`-pi == -3.141592654`, `-e == -2.718281828`, `-sin(pi/2) == -1`, `-(2+3) == -5`, `--5 == 5`) by emitting a unary negation operation (or equivalent `-1 *` grouping) when the negated primary is not a numeric literal.

### 4.4 Implicit Multiplication
During scanning, an implicit `*` (`OPERATOR`) token is automatically inserted between `last_token` and the current token `t`:

- **Upstream rule:** Insert `*` whenever:
  - `last_token ∈ { NUMBER, P_RIGHT }` AND
  - `t ∈ { FUNCTION, CONSTANT, P_LEFT, NUMBER }`.
  - Supported examples:
    - `2(3+4)` → `2 * (3+4) = 14`
    - `(2+3)(4+5)` → `(2+3) * (4+5) = 45`
    - `2π`, `2pi`, `2e` → `2 * π`, `2 * e`
    - `2sin(1)`, `2√4` → `2 * sin(1)`, `2 * √4`
    - `(1+2)3`, `(1+2)π`, `(1+2)sin(1)` → `9`, `3π`, `3 * sin(1)`
- **Clean-room extension:** Also insert implicit `*` when:
  - `last_token == CONSTANT` and `t ∈ { P_LEFT, FUNCTION, CONSTANT, NUMBER }` (so `π(2)`, `2π(3)`, `π√4`, `π2` work cleanly instead of leaving extra values on the stack), AND
  - `last_token == OPERATOR("%")` and `t ∈ { P_LEFT, FUNCTION, CONSTANT, NUMBER }` (so `50%(200)` evaluates as `0.5 * 200 = 100`).
  - *(Note: Once multi-decimal numbers like `1.2.3` are rejected at lex time per §4.2, `NUMBER` followed immediately by `NUMBER` cannot occur via missing operator except through explicit spacing if spaces were token boundaries; keeping spaces stripped means `2 3` remains `23` as in upstream.)*

### 4.5 Parenthesis Matching
- Every `(` increments open-group depth by 1; every `)` decrements it by 1.
- **Error condition:** If depth ever drops below `0` during scanning (e.g., `)(`, `1+1)`) OR is non-zero at end-of-input (e.g., `2+(2`, `(1+1`), raise `"Mismatched parenthesis."`.
- Empty parentheses `()` MUST raise a syntax error rather than evaluating silently.

### 4.6 Operator Precedence, Associativity & Semantics

| Precedence | Symbol(s) | Arity | Associativity | Mathematical Definition | Notes |
| :---: | :---: | :---: | :---: | :--- | :--- |
| **5** *(highest)* | `%` | 1 (postfix) | Left | `x / 100.0` | **Pure scalar percentage**, NOT pocket-calculator relative `%`. E.g. `10 + 5 - 10% = 14.9`; `(2 + 2)% = 0.04`. |
| **4** | `E` | 2 (infix) | Right | `a × 10^b` | Scientific notation operator (`14E-2 = 0.14`, `1.1E2 - 1E1 = 100`). Case-sensitive uppercase `E` (lowercase `e` is Euler's constant). |
| **3** | `^` | 2 (infix) | Right | `pow(a, b)` | Right-associative (`2^3^2 = 2^(3^2) = 512`). |
| **2** | `*`, `×` | 2 (infix) | Left | `a × b` | Multiplication. |
| **2** | `/`, `÷` | 2 (infix) | Left | `a / b` | Floating-point division. |
| **2** | `mod` | 2 (infix) | Left | `fmod(a, b)` | Floating-point remainder (`723 mod 5 = 3`). Keyboard-entered (no dedicated button). |
| **1** *(lowest)* | `+` | 2 (infix) | Left | `a + b` | Addition. |
| **1** | `-`, `−` | 2 (infix) | Left | `a - b` | Binary subtraction. |

*(Parentheses `(...)` override precedence as usual.)*

### 4.7 Functions & Constants

All trigonometric and inverse trigonometric functions operate **strictly in radians**.

#### Supported Functions (14 tokens / 13 operations, all unary)
| Token | Extended UI Button | Tooltip | Definition | Domain (Real) |
| :---: | :---: | :--- | :--- | :--- |
| `sin` | `sin` | Sine | $\sin(x)$ (radians) | $x \in \mathbb{R}$ |
| `cos` | `cos` | Cosine | $\cos(x)$ (radians) | $x \in \mathbb{R}$ |
| `tan` | `tan` | Tangent | $\tan(x)$ (radians) | $x \neq \frac{\pi}{2} + k\pi$ |
| `sinh` | `sinh` | Hyperbolic Sine | $\sinh(x)$ | $x \in \mathbb{R}$ |
| `cosh` | `cosh` | Hyperbolic Cosine | $\cosh(x)$ | $x \in \mathbb{R}$ |
| `tanh` | `tanh` | Hyperbolic Tangent | $\tanh(x)$ | $x \in \mathbb{R}$ |
| `asin` | `sin⁻¹` | Inverse Sine | $\arcsin(x)$ (returns radians in $[-\frac{\pi}{2}, \frac{\pi}{2}]$) | $x \in [-1, 1]$ |
| `acos` | `cos⁻¹` | Inverse Cosine | $\arccos(x)$ (returns radians in $[0, \pi]$) | $x \in [-1, 1]$ |
| `atan` | `tan⁻¹` | Inverse Tangent | $\arctan(x)$ (returns radians in $(-\frac{\pi}{2}, \frac{\pi}{2})$) | $x \in \mathbb{R}$ |
| `log` | `log₁₀` | Logarithm Base 10 | $\log_{10}(x)$ | $x > 0$ |
| `ln` | `ln` | Natural Logarithm | $\ln(x)$ | $x > 0$ |
| `exp` | *(keyboard only)* | — | $e^x$ | $x \in \mathbb{R}$ |
| `sqrt` | *(keyboard alias)* | — | $\sqrt{x}$ | $x \ge 0$ |
| `√` | `√` | Root | $\sqrt{x}$ | $x \ge 0$ |

**Parenthesized vs. unparenthesized function calls:**
- Standard calls use parentheses: `sin(pi ÷ 2)`, `sqrt(144)`, `exp(ln(2.2))`.
- Prefix calls without parentheses on a single value (notably `√423 = 20.566963801`, tested upstream) MUST work.
- *Upstream quirk to note:* In upstream Shunting-Yard, `FUNCTION` tokens are only popped on `)` or end-of-expression (not when lower-precedence operators arrive), which causes unparenthesized `√4 + 1` to evaluate as `√(4 + 1)` instead of `(√4) + 1`. Clean-room implementations should either treat prefix functions as high-precedence unary prefix operators (so `√4 + 1 = 3` and `√(4 + 1) = √5`) or consistently bind them to the immediately following primary/power expression while preserving `√423 = 20.566963801`.

#### Supported Constants (3 tokens / 2 values)
| Token | Extended UI Button | Value (IEEE-754 double) | Formatted (9 decimals) |
| :---: | :---: | :--- | :--- |
| `π`, `pi` | `π` | $\pi \approx 3.141592653589793$ | `3.141592654` |
| `e` | `e` | $e \approx 2.718281828459045$ | `2.718281828` |

### 4.8 Arithmetic Precision, Epsilon Clamping & Output Formatting
- **Internal arithmetic:** IEEE-754 binary64 (`double`).
- **Near-zero clamping:** After each operator or function step, if $|d| < \varepsilon$ (where $\varepsilon = \text{DBL\_EPSILON} \approx 2.220446049250313 \times 10^{-16}$), clamp $d$ to $+0.0$. This ensures results such as `sin(-pi)` or `tan(0.245) - sin(0.245) / cos(0.245)` produce exact `0` rather than `1e-16` noise.
- **String formatting algorithm** (shared identically by Evaluation output, `MR`, and `GT`):
  1. Normalize `-0.0` to `+0.0`.
  2. Format with fixed-point 9 decimal places (`%.9f`, half-to-even rounding).
  3. Replace `"."` with the locale's `decimal_symbol`.
  4. Strip all trailing `"0"` characters from the fractional part (stopping at `decimal_symbol`).
  5. If the string now ends with `decimal_symbol`, strip `decimal_symbol`.
  6. Insert the locale's `separator_symbol` every 3 integer digits moving leftward from the decimal point (or end of integer), strictly after any leading `"-"` sign.
- **Locale formatting examples:**
  - `en_US` (`decimal="."`, `sep=","`): `89 × 56` → `"4,984"`; `144000 / 12` → `"12,000"`; `25.123 - 234.2` → `"-209.077"`; `pi` → `"3.141592654"`.
  - `de_DE` (`decimal=","`, `sep="."`): `89 × 56` → `"4.984"`; `25.000,123 - 234000,2` → `"-209.000,077"`.
  - `fr_FR` (`decimal=","`, `sep=" "`): `144000 / 12` → `"12 000"`.

### 4.9 Error States & Recovery
| Error Category | Example Input | Upstream Behavior | Clean-Room Requirement |
| :--- | :--- | :--- | :--- |
| Unknown character | `2 + @` | InfoBar: `"'@' is unknown."` | InfoBar: `"'@' is unknown."` |
| Invalid identifier | `2 + f`, `foo(1)` | InfoBar: `"'f' is invalid."` | InfoBar: `"'f' is invalid."` |
| Mismatched parens | `2+(2`, `1+1)`, `)(` | InfoBar: `"Mismatched parenthesis."` | InfoBar: `"Mismatched parenthesis."` |
| Syntax / missing operand | `()`, `2+*3`, `2+`, `sin()` | Stack underflow / silent `0` fallback or null deref | InfoBar: `"Malformed expression."` (never crash or silently fabricate `0`) |
| Extra leftover operands | `2 3` (if separated) or bad juxtaposition | Silently returns top of stack | InfoBar: `"Malformed expression."` if final RPN stack depth $\neq 1$ |
| Division / modulo by zero | `1 ÷ 0`, `5 mod 0` | Formats IEEE-754 `inf` / `nan` into entry | InfoBar: `"Cannot divide by zero."` |
| Mathematical domain error | `√(-1)`, `log(0)`, `ln(-2)`, `asin(2)` | Formats IEEE-754 `nan` / `-inf` into entry | InfoBar: `"Math domain error."` |
| Numeric overflow | `10^400`, `exp(1000)` | Formats IEEE-754 `inf` into entry | InfoBar: `"Result is too large."` |

**Recovery contract:**
- On any error, the expression in the entry is **never cleared or overwritten**, allowing immediate cursor-based correction.
- No history record is created, and memory is not mutated.
- Any subsequent edit, `C`/`Escape`, or valid evaluation immediately dismisses the Warning InfoBar.

---

## 5. Extended (Scientific) Mode, Memory & Grand Total

### 5.1 Toggling Basic ↔ Extended
- Controlled by the header bar toggle button (and recommended shortcut `Ctrl+E`).
- Smooth horizontal slide-left reveal/hide transition of the Extended 4×6 grid to the right of the Basic grid.
- **State preservation across toggle:**
  - Entry text, caret position, history, memory register, and any visible error state remain completely intact.
  - Focus returns to the entry at the exact saved caret position.
  - Toggle state is persisted to `extended-shown`.

### 5.2 Complete Extended Mode Function Inventory
- **Grouping (2):** `(` ("Start Group"), `)` ("End Group").
- **Power & Root (2):** `xʸ` (inserts `^`, "Exponent"), `√` ("Root").
- **Logarithms (2):** `log₁₀` (inserts/wraps `log`, "Logarithm Base 10"), `ln` ("Natural Logarithm").
- **Trigonometry, radians (9):** `sin`, `cos`, `tan`, `sinh`, `cosh`, `tanh`, `sin⁻¹` (`asin`), `cos⁻¹` (`acos`), `tan⁻¹` (`atan`).
- **Constants (2):** `π` ("Pi"), `e` ("Euler's Number").
- **Reciprocal (1):** `x⁻¹` ("Reciprocal") — wraps entire entry as `1/(<entry>)` and evaluates immediately.
- **Memory & Grand Total (6):** `MS`, `MR`, `M+`, `M−`, `MC`, `GT`.

**Explicitly NOT in Extended mode:** No `x²` button (use `xʸ` + `2`), no `|x|` (absolute value), no `n!` (factorial), no Deg/Rad switcher, no `asinh`/`acosh`/`atanh`.

### 5.3 Memory Register (`MS`, `MR`, `M+`, `M−`, `MC`)
Each window holds one `double memory_value` initialized to `0.0` (and boolean `has_memory`, initially `false`):

| Button | Initial State | Behavior |
| :---: | :---: | :--- |
| **`MS`** *(Memory Store)* | Enabled | If entry is non-empty: silently evaluates the entry expression (without modifying entry text or adding to history), parses the result into `memory_value`, and enables `MR` and `MC`. On evaluation error, shows Warning InfoBar and leaves memory unchanged. |
| **`MR`** *(Memory Recall)* | **Disabled** | Formats `memory_value` via the standard number formatter (§4.8) and inserts it into the entry at the caret (replacing any active selection). |
| **`M+`** *(Memory Add)* | Enabled | If entry is non-empty: silently evaluates the entry and performs `memory_value += result` (entry text & history unchanged). On error, shows Warning InfoBar. *Clean-room refinement:* Enable `MR` and `MC` if not already enabled (upstream only enables them on `MS`). |
| **`M−`** *(Memory Subtract)* | Enabled | Same as `M+`, performing `memory_value -= result`. *Clean-room refinement:* Enable `MR` and `MC`. |
| **`MC`** *(Memory Clear)* | **Disabled** | Resets `memory_value = 0.0` and disables `MR` and `MC`. |

### 5.4 Grand Total (`GT`)
- Starts **disabled**; becomes **enabled** as soon as at least one entry is recorded in `history`.
- Clicking **`GT`**:
  1. Clears the entry and any active error InfoBar.
  2. Sums the numeric `output` values of every calculation currently stored in `history`.
  3. Formats the sum using the standard number formatter (§4.8) and sets it as the entry text.
  4. Focuses the entry and places the caret at the end of the formatted string (`char_count(formatted_sum)`).
- Does **not** append a new entry to `history`.
- *Clean-room refinement:* Clearing history (or undoing the last history item) MUST also disable `GT` (upstream forgets to reset `button_gt.sensitive = false` on clear).

---

## 6. History Dialog / Tape

### 6.1 Storage & Recording Semantics
- Each window maintains an ordered list of `(expression, result)` string pairs.
- A new record is appended only when `=` succeeds AND `result != expression`.
- Duplicate sequential evaluations of the same plain number are ignored; failed evaluations are never recorded.
- Memory operations (`MS`, `M+`, `M−`) and `GT` do not add history records.

### 6.2 Presentation & Interaction
Clicking the Header Bar **History** button opens the History view (a transient `HistoryDialog` in upstream; may be presented as a popover or transient dialog in Emerald while preserving all semantics below):
- **Title & guidance:** Title `"History"`, explanatory text `"Insert a previous expression or result into the current calculation."`
- **Two-column scrollable tape** (no column headers, minimum height `125` px):
  - **Column 0** (`min_width = 200` px): Original expression (`exp`)
  - **Column 1** (`min_width = 75` px): Formatted result (`output`)
- **Reverse chronological order:** Most recent calculation appears at row `0` (top). If the user evaluates a new expression while History is open, the new row is live-prepended to the top.
- **Value selector ("Value to insert:"):** Radio button group offering:
  - `Expression` (Column 0)
  - `Result` (Column 1 — **selected by default**)
- **Actions:**
  - **`Insert`** *(suggested action)*: If a row is selected, inserts either its `Result` or `Expression` (per the active radio button) into the active calculator entry at the current caret position (replacing any active selection in clean-room), advances the caret past the inserted text, refocuses the entry, and closes the History view. *(Clean-room convenience: double-clicking a row may also trigger Insert.)*
  - **`Clear History`** *(destructive action)*: Removes all entries from the window's history list, disables `History`, `ANS`, and `GT`, and closes the History view.
  - **`Close`** (or `Escape` / outside click for popover): Dismisses the History view without modifying the entry or history.

---

## 7. Full Keyboard Mapping

### 7.1 Direct Expression Input (Main Keyboard & Numpad)
Because the expression entry retains focus during normal operation, all printable math keys type directly into it:

| Main Keyboard | Numpad | Resulting Entry Input / Action |
| :--- | :--- | :--- |
| `0`–`9` | `KP_0`–`KP_9` | Inserts digit `0`–`9` |
| `.` or `,` | `KP_Decimal`, `KP_Separator` | Inserts active locale radix (`RADIXCHAR`) |
| `+` | `KP_Add` | Inserts `+` |
| `-` | `KP_Subtract` | Inserts `-` |
| `*` | `KP_Multiply` | Live-normalized to `×` |
| `/` | `KP_Divide` | Live-normalized to `÷` |
| `^` | — | Inserts `^` (exponent) |
| `%` | — | Inserts `%` (percentage) |
| `(` / `)` | — | Inserts `(` / `)` |
| `a`–`z`, `A`–`Z` | — | Types function/operator/constant identifiers (`sin`, `cos`, `tan`, `sinh`, `cosh`, `tanh`, `asin`, `acos`, `atan`, `log`, `ln`, `exp`, `sqrt`, `mod`, `pi`, `e`, `E`) |

### 7.2 Evaluation, Editing & Navigation Keys
| Shortcut | Scope | Behavior | Status |
| :--- | :--- | :--- | :--- |
| `Enter` / `Return` / `KP_Enter` | Entry / Window | Evaluate expression (`=`) | Upstream |
| `=` / `KP_Equal` | Entry / Window | Evaluate expression (`=`) *(Upstream types literal `'='` which fails lexing; clean-room MUST intercept `=` / `KP_Equal` to trigger Evaluate)* | Clean-room addition |
| `Escape` | Window | Clear entry (`C`) and dismiss error InfoBar | Upstream |
| `Backspace` | Entry | Delete selection, or delete single character before caret | Upstream |
| `Delete` / `KP_Delete` | Entry | Delete selection, or delete single character after caret | Upstream |
| `Left` / `Right` | Entry | Move caret one character left / right | Upstream |
| `Shift+Left` / `Shift+Right` | Entry | Extend selection one character left / right | Upstream |
| `Ctrl+Left` / `Ctrl+Right` | Entry | Move caret by token/word | Upstream |
| `Home` / `End` | Entry | Move caret to start / end of expression (`+Shift` extends selection) | Upstream |
| `Ctrl+A` | Entry | Select entire expression | Upstream |
| `Tab` / `Shift+Tab` | Window | Move keyboard focus across keypad & header controls (`Space`/`Enter` activates) | Upstream |

### 7.3 Application, Clipboard & Mode Shortcuts
| Shortcut | Action | Exact Behavior | Status |
| :--- | :--- | :--- | :--- |
| `Ctrl+C` | Copy | If entry text is selected, copies the selected substring. **If nothing is selected, copies the entire entry text** to clipboard. | Upstream |
| `Ctrl+V` | Paste | Reads clipboard text and splices it over the current selection (or at caret), moving caret to the end of the pasted text. | Upstream |
| `Ctrl+X` | Cut | Cuts selected text from entry to clipboard (standard entry action). | Upstream |
| `Ctrl+Z` | Undo | Pops the last history item and restores its original expression into the entry. | Upstream |
| `Ctrl+Q` | Quit | Closes the Calculator application. | Upstream |
| `Ctrl+E` | Toggle Extended | Toggles the Extended (scientific) keypad drawer. *(Not bound upstream; recommended ergonomic shortcut.)* | Clean-room addition |
| `Ctrl+H` | Open History | Opens the History view when history is non-empty. *(Not bound upstream; recommended ergonomic shortcut.)* | Clean-room addition |

---

## 8. Canonical Verification Matrix

Any clean-room implementation MUST pass all of the following behavioral cases (assuming `en_US` locale `decimal="."`, `sep=","` unless noted):

### 8.1 Core Arithmetic & Precedence
| Expression | Expected Result | Verifies |
| :--- | :--- | :--- |
| `0+0` | `0` | Zero formatting & trailing-zero stripping |
| `4.23 + 1.11` | `5.34` | Decimal addition |
| `.13 + .51` | `0.64` | Leading-radix `NULL_NUMBER` normalization |
| `25.123 - 234.2` | `-209.077` | Negative decimal result |
| `89 * 56` | `4,984` | Thousands grouping |
| `144000 / 12` | `12,000` | Multi-group integer formatting |
| `2 + 2 * 2.2` | `6.4` | Multiplication before addition |
| `(2 + 2) * 2.2` | `8.8` | Parenthesis grouping |
| `2^5` | `32` | Exponentiation |
| `2^3^2` | `512` | Right-associative exponentiation |
| `723 mod 5` | `3` | Modulo operator |
| `2%` | `0.02` | Postfix scalar percentage |
| `(2 + 2)% - 0.04` | `0` | Percentage on grouped expression |
| `10 + 5 - 10%` | `14.9` | Scalar (non-relative) percentage |
| `10 - 10% + 5` | `14.9` | Precedence of `%` over `+`/`-` |
| `14E-2` | `0.14` | Scientific notation `E` with negative exponent |
| `1.1E2 - 1E1` | `100` | Scientific notation precedence |

### 8.2 Unary Negation & Implicit Multiplication
| Expression | Expected Result | Verifies |
| :--- | :--- | :--- |
| `5 × -2` | `-10` | Unary minus after binary operator |
| `-5 * -2` | `10` | Leading and post-operator unary minus |
| `-1 / −1` | `1` | Unicode minus `−` accepted as unary |
| `-1 / (−1)` | `1` | Unary minus after `(` |
| `3456^-0.5 * sqrt(3456)` | `1` | Negative exponent |
| `-.25^2` | `0.0625` | Upstream-compatible literal negation before `^` |
| `-.25*.25` | `-0.0625` | Negated leading-dot decimal |
| `-.2 - -.2` | `0` | Double unary minus around subtraction |
| `2(3+4)` | `14` | Implicit multiplication `NUMBER` + `(` |
| `(2+3)(4+5)` | `45` | Implicit multiplication `)` + `(` |
| `2π` | `6.283185307` | Implicit multiplication `NUMBER` + `CONSTANT` |
| `-(2+3)` | `-5` | Clean-room unary negation on parenthesized group |
| `-pi` | `-3.141592654` | Clean-room unary negation on constant |

### 8.3 Scientific Functions (Radians) & Constants
| Expression | Expected Result | Verifies |
| :--- | :--- | :--- |
| `pi`, `(π)` | `3.141592654` | Pi constant & 9-decimal rounding |
| `e` | `2.718281828` | Euler's constant |
| `sqrt(144)` | `12` | Square root function |
| `√423` | `20.566963801` | Prefix `√` without parentheses |
| `sin(pi ÷ 2)` | `1` | Radians mode |
| `sin(-pi)` | `0` | Near-zero epsilon clamping |
| `cos(90)` | `-0.448073616` | Confirms radians (not degrees) |
| `sinh(2)` | `3.626860408` | Hyperbolic sine |
| `cosh(2)` | `3.762195691` | Hyperbolic cosine |
| `sin(0.123)^2 + cos(0.123)^2` | `1` | Trig identity & function + power precedence |
| `tan(0.245) - sin(0.245) / cos(0.245)` | `0` | Epsilon clamping |
| `asin(0.532) + acos(0.532)` | `1.570796327` | Inverse trig ($\pi/2$) |
| `atan(1)` | `0.785398163` | Inverse tangent ($\pi/4$) |
| `exp(ln(2.2))` | `2.2` | `exp` and `ln` |
| `e^5.25 / exp(5.25)` | `1` | Constant `e` vs `exp()` |
| `10^(log(2.2))` | `2.2` | Base-10 `log` |

### 8.4 Locale Formatting
| Input | Locale (`decimal`, `sep`) | Expected Result |
| :--- | :---: | :--- |
| `25,123 - 234,2` | `( ",", "." )` | `-209,077` |
| `25.000,123 - 234000,2` | `( ",", "." )` | `-209.000,077` |
| `89 * 56` | `( ",", "." )` | `4.984` |
| `144000 / 12` | `( ",", " " )` | `12 000` |

### 8.5 Error & Interactive Workflow Checks
- `2+(2`, `(1+1`, `1+1)`, `)(` → Warning InfoBar `"Mismatched parenthesis."`, expression preserved.
- `2+f` → Warning InfoBar `"'f' is invalid."`, expression preserved.
- `1/0` → Warning InfoBar `"Cannot divide by zero."`, expression preserved, no history added.
- `√(-1)`, `log(0)`, `asin(2)` → Warning InfoBar `"Math domain error."`, expression preserved.
- Select `2+3` in `1+2+3`, click `sin` → entry becomes `1+sin(2+3)`, caret after `)`.
- Evaluate `2+3` (`5`), then `10*2` (`20`), click `GT` → entry becomes `25`.
- Enter `√4`, click `MS`, clear entry, click `MR` → inserts `2`; enter `3`, click `M+`, clear, click `MR` → inserts `5`; click `MC` → disables `MR` and `MC`.
- Evaluate `2+2` (`4`), press `Ctrl+Z` → entry restores `2+2`.
- With entry `42` and nothing selected, press `Ctrl+C` → clipboard contains `"42"`.
