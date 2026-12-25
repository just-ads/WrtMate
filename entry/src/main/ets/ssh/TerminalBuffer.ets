const MAX_ROWS: number = 300
const MAX_COLUMNS: number = 512
const MAX_PARAMS: number = 32

enum ParseState {
  Text, Escape, Intermediate, Csi, StringBody, StringEscape
}

export class TerminalBuffer {
  private lines: string[][] = [[]]
  private row: number = 0
  private column: number = 0
  private state: ParseState = ParseState.Text
  private params: string = ''
  private invalid: boolean = false
  private highSurrogate: string = ''

  clear(): void {
    this.lines = [[]]
    this.row = 0
    this.column = 0
    this.state = ParseState.Text
    this.params = ''
    this.invalid = false
    this.highSurrogate = ''
  }

  text(): string {
    return this.lines.map((line: string[]) => line.join('')).join('\n')
  }

  write(chunk: string): void {
    for (let i = 0; i < chunk.length; i++) {
      const code = chunk.charCodeAt(i)
      const ch = chunk.charAt(i)
      if (this.highSurrogate.length > 0) {
        const high = this.highSurrogate
        this.highSurrogate = ''
        if (code >= 0xdc00 && code <= 0xdfff) {
          this.put(high + ch)
          continue
        }
        this.put('\ufffd')
      }
      if (this.state !== ParseState.Text || code === 27 || (code >= 128 && code <= 159)) {
        this.control(code, ch)
      } else if (code === 13) {
        this.column = 0
      } else if (code === 10) {
        if (this.row === MAX_ROWS - 1) {
          this.lines.shift()
          this.lines.push([])
        } else {
          this.moveTo(this.row + 1)
        }
        this.column = 0
      } else if (code === 8) {
        this.column = Math.max(0, this.column - 1)
      } else if (code === 9) {
        this.column = Math.min(MAX_COLUMNS, this.column + 8 - this.column % 8)
      } else if (code >= 0xd800 && code <= 0xdbff) {
        this.highSurrogate = ch
      } else if (code >= 32 && code !== 127) {
        this.put(ch)
      }
    }
  }

  private put(ch: string): void {
    if (this.column >= MAX_COLUMNS) {
      return
    }
    const line = this.lines[this.row]
    while (line.length < this.column) {
      line.push(' ')
    }
    line[this.column++] = ch
  }

  private moveTo(row: number): void {
    this.row = Math.max(0, Math.min(MAX_ROWS - 1, row))
    while (this.lines.length <= this.row) {
      this.lines.push([])
    }
  }

  private control(code: number, ch: string): void {
    // Discard OSC and other string controls without accumulating their payload.
    if (this.state === ParseState.StringBody || this.state === ParseState.StringEscape) {
      if (code === 7 || code === 156 || (this.state === ParseState.StringEscape && ch === '\\')) {
        this.state = ParseState.Text
      } else {
        this.state = code === 27 ? ParseState.StringEscape : ParseState.StringBody
      }
    } else if (code === 27) {
      this.state = ParseState.Escape
    } else if (code === 155 || (this.state === ParseState.Escape && ch === '[')) {
      this.state = ParseState.Csi
      this.params = ''
      this.invalid = false
    } else if (code === 157 || (this.state === ParseState.Escape && ']PX^_'.includes(ch))) {
      this.state = ParseState.StringBody
    } else if (this.state === ParseState.Csi) {
      if (code >= 64 && code <= 126) {
        this.state = ParseState.Text
        if (!this.invalid) {
          this.applyCsi(ch)
        }
      } else if (this.params.length < MAX_PARAMS && ((code >= 48 && code <= 57) || ch === ';')) {
        this.params += ch
      } else {
        this.invalid = true
      }
    } else {
      this.state = code >= 32 && code <= 47 ? ParseState.Intermediate : ParseState.Text
    }
  }

  private applyCsi(command: string): void {
    if (!'ABCDEFGHfdKJ'.includes(command)) {
      return
    }
    const args = this.params.split(';')
    const mode = Number(args[0])
    const count = Math.max(1, mode)
    switch (command) {
      case 'A':
      case 'F':
        this.moveTo(this.row - count)
        if (command === 'F') this.column = 0
        break
      case 'B':
      case 'E':
        this.moveTo(this.row + count)
        if (command === 'E') this.column = 0
        break
      case 'C':
        this.column = Math.min(MAX_COLUMNS - 1, this.column + count)
        break
      case 'D':
        this.column = Math.max(0, this.column - count)
        break
      case 'G':
        this.column = Math.min(MAX_COLUMNS - 1, count - 1)
        break
      case 'd':
        this.moveTo(count - 1)
        break
      case 'H':
      case 'f':
        this.moveTo(count - 1)
        this.column = Math.min(MAX_COLUMNS - 1, Math.max(0, Number(args[1] ?? '1') - 1))
        break
      case 'J':
      case 'K':
        this.erase(command === 'J', mode)
        break
    }
  }

  private erase(screen: boolean, mode: number): void {
    const line = this.lines[this.row]
    if (mode === 0) {
      line.length = Math.min(line.length, this.column)
      if (screen) this.lines.length = this.row + 1
    } else if (mode === 1) {
      line.fill(' ', 0, this.column + 1)
      if (screen) {
        for (let i = 0; i < this.row; i++) {
          this.lines[i].length = 0
        }
      }
    } else if (mode === 2) {
      if (screen) {
        this.clear()
      } else {
        line.length = 0
      }
    }
  }
}
