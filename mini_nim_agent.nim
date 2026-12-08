## mini-nim-agent: minimal shell-based SWE agent with a persistent PTY.
## The terminal can be taken over between agent requests or with --attach.

import std/[httpclient, json, monotimes, os, posix, strutils, sysrand, times]
import posix/termios
import ngum/menu
import tea/runtime

proc forkpty(m: var cint, n: cstring, t: pointer, w: pointer): Pid
  {.importc: "forkpty", header: "\"pty.h\"", sideEffect.}
var environ {.importc: "environ".}: cstringArray
var TIOCSWINSZ {.importc: "TIOCSWINSZ", header: "\"sys/ioctl.h\"".}: culong

const
  sentinel = "COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT"
  usageText = """mini-nim-agent — a small software engineering agent with a persistent terminal

Usage:
  mini-nim-agent [options] [task...]
  mini-nim-agent --attach

Run without arguments for interactive provider, model, and task setup.
Non-interactive sessions require a task and model.

Options:
  -m, --model ID       Model ID (default: MINI_NIM_AGENT_MODEL or interactive selection)
  -t, --task TEXT      Task to solve; positional words also form the task
  -o, --output PATH    Trajectory file (default: mini-nim-agent.traj.json)
      --base-url URL   OpenAI-compatible API base URL
      --api-key KEY    API key; prefer an environment variable to avoid shell history
      --step-limit N   Maximum model calls; 0 means unlimited (default: 0)
      --cmd-timeout S  Command timeout in seconds (default: 120)
      --no-live        Do not mirror shell output
      --attach         Open the shell directly; Ctrl-] returns
  -h, --help           Show this help

Environment:
  MINI_NIM_AGENT_MODEL, MINI_NIM_AGENT_BASE_URL
  OPENROUTER_API_KEY, KILO_API_KEY, OPENCODE_ZEN_API_KEY,
  OPENCODE_GO_API_KEY, OPENCODE_API_KEY, OPENAI_API_KEY

Examples:
  mini-nim-agent
  OPENROUTER_API_KEY=... mini-nim-agent -m provider/model -t 'Fix the tests'
  mini-nim-agent --base-url http://localhost:8000/v1 -m my-model 'Explain this repo'

The model can execute commands with your permissions. Use an isolated environment.
At the task prompt: /key sets the key for this run; /help lists setup commands.
During a run, press t between steps to take over; Ctrl-] returns to the agent."""

type
  ExecResult = object
    output: string
    returncode: int
    timedOut: bool
    submitted: bool
    submission: string
  Env = ref object
    masterFd: cint
    pid: Pid
    timeoutSec: int
    mirror: bool

proc setNonBlock(fd: cint) =
  let f = fcntl(fd, F_GETFL)
  if f >= 0:
    discard fcntl(fd, F_SETFL, f or O_NONBLOCK)

proc setEcho(fd: cint, on: bool) =
  var t: Termios
  if tcGetAttr(fd, t.addr) == 0:
    if not on:
      t.c_lflag = t.c_lflag and not ECHO
    else:
      t.c_lflag = t.c_lflag or ECHO
    discard tcSetAttr(fd, 0.cint, t.addr)

proc spawn(e: Env) =
  var envp: seq[cstring] = @[]
  var i = 0
  while not environ[i].isNil:
    let s = $environ[i]
    if not (s.startsWith("PS1=") or s.startsWith("PS2=") or s.startsWith("ENV=")):
      envp.add(environ[i])
    inc i
  envp.add("PS1=".cstring); envp.add("PS2=".cstring); envp.add(nil.cstring)
  var argv = @["/bin/bash".cstring, "--noprofile".cstring, "--norc".cstring, "-i".cstring, nil.cstring]
  var master: cint = -1
  let pid = forkpty(master, nil, nil, nil)
  if pid == 0:
    discard execve("/bin/bash".cstring, cast[cstringArray](addr argv[0]),
      cast[cstringArray](addr envp[0]))
    quit(127)
  doAssert pid > 0.Pid, "forkpty failed"
  e.pid = pid
  e.masterFd = master
  var ws: IOctl_WinSize
  if ioctl(0.cint, TIOCGWINSZ, ws.addr) == 0 and (ws.ws_col > 0 or ws.ws_row > 0):
    discard ioctl(master, TIOCSWINSZ, ws.addr)
  setEcho(master, false)
  setNonBlock(master)
  var buf: array[4096, char]
  let until = epochTime() + 0.3
  while until > epochTime():
    let n = read(master, addr buf[0], buf.len.cint)
    if n > 0:
      if e.mirror:
        discard write(1.cint, addr buf[0], n.int)
    else:
      sleep(10)

proc exec(e: Env, command: string): ExecResult =
  if e.masterFd == -1:
    spawn(e)
  var marker = "__MINI_NIM_AGENT_RC_"
  for b in urandom(12):
    marker.add(toHex(int(b), 2))
  marker.add("__")
  let script = command & "\necho " & marker & "$?\n"
  var buf: array[8192, char]
  var outp = ""
  var mirrored = 0
  var written = 0
  var status: cint = 0
  var reaped = false
  var timedOut = false
  var grace = 0.0
  var rc = -1
  var clean = ""
  var done = false
  let deadline = epochTime() + float64(max(e.timeoutSec, 1))
  while not done:
    if script.len > written:
      let chunk = min(4096, script.len - written)
      let p = cast[ptr char](cast[uint](script.cstring) + uint(written))
      let n = write(e.masterFd, p, chunk.int)
      if n > 0:
        written += n.int
    while true:
      let n = read(e.masterFd, addr buf[0], buf.len.cint)
      if n > 0:
        for i in 0 .. n.int - 1:
          outp.add(buf[i])
      else:
        break
    let mi = outp.find(marker)
    if e.mirror:
      let safeEnd = if mi >= 0: mi else: max(0, outp.len - marker.len + 1)
      if safeEnd > mirrored:
        discard write(1.cint, unsafeAddr outp[mirrored], safeEnd - mirrored)
        mirrored = safeEnd
    if mi > -1:
      var j = mi + marker.len
      var digits = ""
      while not (j >= outp.len) and outp[j] in '0'..'9':
        digits.add(outp[j])
        inc j
      if digits.len > 0 and not (j >= outp.len) and (outp[j] == '\n' or outp[j] == '\r'):
        rc = parseInt(digits)
        var endIdx = j
        while not (endIdx >= outp.len) and outp[endIdx] != '\n':
          inc endIdx
        clean = (if mi > 0: outp[0 .. mi - 1] else: "") &
          (if endIdx + 1 >= outp.len: "" else: outp[endIdx + 1 .. outp.len - 1])
        done = true
    if done:
      break
    if not reaped and waitpid(e.pid, status, WNOHANG) == e.pid:
      reaped = true
      break
    let now = epochTime()
    if not timedOut and now >= deadline:
      timedOut = true
      grace = now + 2.0
      var c: char = '\x03'
      discard write(e.masterFd, addr c, 1.int)
    elif timedOut and now >= grace:
      discard kill(e.pid, SIGKILL)
      discard waitpid(e.pid, status, 0)
      reaped = true
      break
    sleep(5)
  if not done:
    if e.mirror and mirrored < outp.len:
      discard write(1.cint, unsafeAddr outp[mirrored], outp.len - mirrored)
    clean = outp
  if not reaped and e.masterFd >= 0:
    reaped = waitpid(e.pid, status, WNOHANG) == e.pid
  if reaped:
    if e.masterFd >= 0:
      discard close(e.masterFd)
      e.masterFd = -1
      e.pid = 0.Pid
    if WIFEXITED(status):
      rc = WEXITSTATUS(status).int
    elif WIFSIGNALED(status):
      rc = -WTERMSIG(status).int
  if timedOut:
    rc = -1
  var submitted = false
  var submission = ""
  if not timedOut and rc == 0:
    let s = clean.strip(leading = true)
    let nl = s.find('\n')
    let first = if nl == -1: s else: s[0 .. nl - 1]
    if first.strip() == sentinel:
      submitted = true
      submission = if nl == -1 or nl + 1 >= s.len: "" else: s[nl + 1 .. s.len - 1]
  ExecResult(output: clean, returncode: rc, timedOut: timedOut, submitted: submitted, submission: submission)

var savedT: Termios
var saved = false
var savedFlags: cint = -1

proc rawStdin(): bool =
  if isatty(0.cint) != 1 or tcGetAttr(0.cint, savedT.addr) != 0:
    return false
  savedFlags = fcntl(0.cint, F_GETFL)
  var r = savedT
  r.c_lflag = r.c_lflag and not (ICANON or ECHO or ISIG)
  discard tcSetAttr(0.cint, 0.cint, r.addr)
  saved = true
  setNonBlock(0.cint)
  true

proc restoreStdin() =
  if saved:
    discard tcSetAttr(0.cint, 0.cint, savedT.addr)
    if savedFlags >= 0:
      discard fcntl(0.cint, F_SETFL, savedFlags)
    saved = false

proc takeover(e: Env) =
  if e.masterFd == -1:
    spawn(e)
  let wasRaw = saved or rawStdin()
  setEcho(e.masterFd, true)
  let hint = "\r\n[mini-nim-agent tty: Ctrl-] back to agent]\r\n"
  discard write(1.cint, cast[ptr char](hint.cstring), hint.len.int)
  var buf: array[4096, char]
  var done = false
  while not done:
    let ni = read(0.cint, addr buf[0], buf.len.cint)
    if ni > 0:
      var i = 0
      while not (i >= ni.int):
        if buf[i] == '\x1d':
          done = true
          break
        discard write(e.masterFd, addr buf[i], 1.int)
        inc i
    elif ni == 0:
      done = true
    if done:
      break
    let no = read(e.masterFd, addr buf[0], buf.len.cint)
    if no > 0:
      discard write(1.cint, addr buf[0], no.int)
    var st: cint = 0
    if waitpid(e.pid, st, WNOHANG) == e.pid:
      discard close(e.masterFd)
      e.masterFd = -1
      e.pid = 0.Pid
      done = true
    sleep(5)
  if e.masterFd >= 0:
    setEcho(e.masterFd, false)
  if not wasRaw:
    restoreStdin()

type
  Config = object
    modelName: string
    baseUrl: string
    apiKey: string
    stepLimit: int
    cmdTimeout: int
    outputPath: string
    mirror: bool
    attachOnly: bool

const providers = [
  ("OpenRouter", "OPENROUTER_API_KEY", "https://openrouter.ai/api/v1"),
  ("Kilo", "KILO_API_KEY", "https://api.kilo.ai/api/gateway"),
  ("OpenCode Zen", "OPENCODE_ZEN_API_KEY", "https://opencode.ai/zen/v1"),
  ("OpenCode Go", "OPENCODE_GO_API_KEY", "https://opencode.ai/zen/go/v1"),
  ("OpenCode", "OPENCODE_API_KEY", "https://opencode.ai/zen/v1"),
  ("OpenAI", "OPENAI_API_KEY", "https://api.openai.com/v1")]

proc runMenu(root: MenuNode): MenuState =
  # ngum 0.4 disables terminal output processing but renders bare LF.
  runtime.run(
    proc(): MenuState = newMenuState(root),
    proc(state: var MenuState, msg: Msg): Cmd =
      menuUpdate(state, msg, defaultKeys(), getMonoTime(), 12),
    proc(state: MenuState): string = menuRender(state, maxRows = 12).replace("\n", "\r\n") & "\r\n")

proc prompt(label: string): string =
  stderr.write(label)
  stderr.flushFile()
  try:
    result = stdin.readLine().strip()
  except EOFError:
    result = ""

proc promptSecret(): string =
  stderr.write("API key (not saved): ")
  stderr.flushFile()
  var original: Termios
  if tcGetAttr(0.cint, original.addr) != 0:
    stderr.writeLine("mini-nim-agent: cannot securely read an API key from this terminal")
    return ""
  var modified = original
  modified.c_lflag = modified.c_lflag and not ECHO
  if tcSetAttr(0.cint, 0.cint, modified.addr) != 0:
    stderr.writeLine("mini-nim-agent: cannot disable terminal echo")
    return ""
  try:
    result = stdin.readLine().strip()
  except EOFError:
    discard
  finally:
    discard tcSetAttr(0.cint, 0.cint, original.addr)
    stderr.writeLine("")


proc configureProvider(cfg: var Config, interactive: bool): bool =
  if cfg.baseUrl.len > 0:
    cfg.baseUrl = cfg.baseUrl.strip(chars = {'/'}, leading = false)
    if cfg.apiKey.len == 0:
      for (_, key, url) in providers:
        if cfg.baseUrl == url and getEnv(key).len > 0:
          cfg.apiKey = getEnv(key)
          break
    if interactive and cfg.apiKey.len == 0:
      stderr.writeLine("mini-nim-agent: no API key configured; use /key at the task prompt")
    return true
  var available: seq[int]
  for i, (_, key, _) in providers:
    if getEnv(key).len > 0:
      available.add(i)
  var chosen = -1
  if interactive and (available.len > 1 or (available.len == 0 and cfg.apiKey.len == 0)):
    var choices: seq[MenuNode]
    for i, (name, key, _) in providers:
      if available.len == 0 or i in available:
        choices.add(itemNode(name, action($i), hint = if getEnv(key).len > 0: key else: ""))
    if available.len == 0:
      choices.add(itemNode("Custom OpenAI-compatible endpoint", action("custom")))
    let selected = runMenu(newMenu("Choose a provider", choices))
    if selected.cancelled or selected.command.id.len == 0:
      return false
    if selected.command.id == "custom":
      cfg.baseUrl = prompt("API base URL: ").strip(chars = {'/'}, leading = false)
      if cfg.baseUrl.len == 0:
        return false
    else:
      chosen = parseInt(selected.command.id)
  elif available.len > 0:
    chosen = available[0]
  else:
    cfg.baseUrl = "https://api.openai.com/v1"
  if chosen >= 0:
    cfg.baseUrl = providers[chosen][2]
    if cfg.apiKey.len == 0:
      cfg.apiKey = getEnv(providers[chosen][1])
  if interactive and cfg.apiKey.len == 0:
    if chosen >= 0:
      stderr.writeLine("mini-nim-agent: no API key configured. Set one with /key, or before launching with: export ",
        providers[chosen][1], "='your-api-key'")
    else:
      stderr.writeLine("mini-nim-agent: no API key configured; use /key at the task prompt")
  true

const
  fillError = "Tool call error: {{error}}. Reply with at least one bash tool call, or submit: echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT"
  instanceTemplate = """Please solve this issue: {{task}}

You execute bash commands in a persistent shell terminal (cd/export persist).
Each reply: brief reasoning plus at least one bash tool call.
To finish, run exactly: echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT
Optionally followed on the next lines by your final output.
"""

let bashTool = %*{"type": "function", "function": {"name": "bash", "description": "Run a command in the persistent bash terminal.", "parameters": {"type": "object", "properties": {"command": {"type": "string"}}, "required": @["command"]}}}

proc chooseModel(cfg: Config): string =
  if isatty(0.cint) != 1 or isatty(1.cint) != 1:
    stderr.writeLine("mini-nim-agent: no model given; use --model or MINI_NIM_AGENT_MODEL in non-interactive sessions")
    return ""
  var choices = @[itemNode("Enter a model ID", action("manual"))]
  try:
    let client = newHttpClient(timeout = 15000)
    defer: client.close()
    if cfg.apiKey.len > 0:
      client.headers = newHttpHeaders({"Authorization": "Bearer " & cfg.apiKey})
    let response = client.get(cfg.baseUrl & "/models")
    if int(response.code) >= 300:
      raise newException(ValueError, "HTTP " & $int(response.code))
    let data = parseJson(response.body){"data"}
    if data.isNil or data.kind != JArray:
      raise newException(ValueError, "invalid model list")
    for model in data:
      let id = model{"id"}.getStr("")
      if id.len > 0:
        choices.add(itemNode(id, action("model", id)))
  except CatchableError as e:
    stderr.writeLine("mini-nim-agent: could not load models: ", e.msg, "; enter a model ID manually")
  let selected = runMenu(newMenu("Choose a model", choices))
  if selected.cancelled:
    return ""
  if selected.command.id == "model":
    return selected.command.payload
  if selected.command.id == "manual":
    stderr.write("Model ID: ")
    stderr.flushFile()
    try:
      return stdin.readLine().strip()
    except EOFError:
      return ""

proc queryModel(cfg: Config, messages: seq[JsonNode]): JsonNode =
  let body = %*{"model": cfg.modelName, "messages": messages, "tools": [bashTool]}
  var headers = newHttpHeaders({"Content-Type": "application/json"})
  if cfg.apiKey.len > 0:
    headers["Authorization"] = "Bearer " & cfg.apiKey
  let client = newHttpClient(timeout = 300000)
  defer: client.close()
  client.headers = headers
  var lastErr = ""
  for attempt in 0 .. 2:
    try:
      let resp = client.request(cfg.baseUrl & "/chat/completions", httpMethod = HttpPost, body = $body)
      if int(resp.code) >= 300:
        raise newException(ValueError, "HTTP " & $int(resp.code) & ": " & resp.body)
      let parsed = parseJson(resp.body)
      if not parsed{"error"}.isNil and parsed{"error"}.kind != JNull:
        raise newException(ValueError, $parsed["error"])
      return parsed
    except CatchableError as e:
      lastErr = e.msg
      if attempt >= 2:
        break
      sleep(1000 * (1 shl attempt))
  raise newException(ValueError, "model request failed: " & lastErr)

proc observation(res: ExecResult, timeoutSec: int): string =
  var outp = res.output
  if outp.len >= 10000:
    outp = outp[0 .. 4999] & "\n...elided...\n" & outp[outp.len - 5000 .. outp.len - 1]
  var obs = %*{"returncode": res.returncode, "output": outp}
  if res.timedOut:
    obs["exception_info"] = %("command timed out after " & $timeoutSec & " seconds")
  $obs

proc saveTraj(path: string, messages: seq[JsonNode], cfg: Config, nCalls: int, cost: float64, status: string, submission: string) =
  let root = %*{"trajectory_format": "mini-nim-agent-0.1", "info": {"exit_status": status, "submission": submission, "model_stats": {"instance_cost": cost, "api_calls": nCalls}, "config": {"model": cfg.modelName, "base_url": cfg.baseUrl}}, "messages": messages}
  try:
    writeFile(path, $root)
  except IOError as e:
    stderr.writeLine("mini-nim-agent: could not save trajectory: ", e.msg)

proc addExit(messages: var seq[JsonNode], status: string, submission: string) =
  messages.add(%*{"role": "exit", "content": submission, "extra": {"exit_status": status, "submission": submission}})

proc runAgent(cfg: Config, env: Env, task: string, interactive: bool): tuple[status: string, submission: string] =
  var messages: seq[JsonNode] = @[%*{"role": "system", "content": "You are a helpful assistant that can interact with a computer."}, %*{"role": "user", "content": instanceTemplate.replace("{{task}}", task)}]
  var nCalls = 0
  var cost = 0.0
  var consec = 0
  var status = ""
  var submission = ""
  while status.len == 0:
    if interactive:
      var kb: array[64, char]
      while true:
        let n = read(0.cint, addr kb[0], kb.len.cint)
        if n > 0:
          for i in 0 .. n.int - 1:
            if kb[i] == 't':
              takeover(env)
              echo "[mini-nim-agent] agent resuming"
            elif kb[i] == '\x03' and env.masterFd >= 0:
              var c: char = '\x03'
              discard write(env.masterFd, addr c, 1.int)
        else:
          break
    if cfg.stepLimit > 0 and nCalls >= cfg.stepLimit:
      status = "LimitsExceeded"
      addExit(messages, status, submission)
      break
    inc nCalls
    if interactive:
      stderr.writeLine("[mini-nim-agent] requesting model response (step ", nCalls, ")")
    var resp: JsonNode
    try:
      resp = queryModel(cfg, messages)
    except Exception as e:
      status = "ModelError"
      submission = e.msg
      addExit(messages, status, submission)
      break
    let usage = resp{"usage", "cost"}
    if not usage.isNil and usage.kind in {JFloat, JInt}:
      cost += usage.getFloat(0.0)
    let choices = resp{"choices"}
    if choices.isNil or choices.kind != JArray or choices.len == 0 or
        choices[0]{"message"}.isNil or choices[0]{"message"}.kind != JObject:
      status = "ModelError"
      submission = "model response did not contain a valid assistant message"
      addExit(messages, status, submission)
      break
    let msg = choices[0]["message"]
    messages.add(msg)
    let text = msg{"content"}
    if not text.isNil and text.kind == JString and text.getStr().len > 0:
      echo text.getStr()
    let tcs = msg{"tool_calls"}
    let calls = if tcs.isNil or tcs.kind != JArray: @[] else: tcs.getElems()
    var fmtErr = ""
    if calls.len == 0:
      fmtErr = "no tool call in response"
    else:
      for tc in calls:
        let callId = tc{"id"}.getStr("")
        if callId.len == 0:
          status = "ModelError"
          submission = "model returned a tool call without an ID"
          addExit(messages, status, submission)
          break
        let fnNode = tc{"function"}
        let name = fnNode{"name"}.getStr("")
        var command = ""
        try:
          command = parseJson(fnNode{"arguments"}.getStr("")){"command"}.getStr("")
        except CatchableError:
          command = ""
        if name != "bash" or command.len == 0:
          fmtErr = "bad tool call"
          messages.add(%*{"role": "tool", "tool_call_id": callId, "content": "Invalid tool call: expected bash with a non-empty command."})
          continue
        let res = exec(env, command)
        if res.submitted:
          status = "Submitted"
          submission = res.submission
          addExit(messages, status, submission)
          break
        messages.add(%*{"role": "tool", "tool_call_id": callId, "content": observation(res, cfg.cmdTimeout)})
    if status.len > 0:
      break
    if fmtErr.len > 0:
      inc consec
      messages.add(%*{"role": "user", "content": fillError.replace("{{error}}", fmtErr)})
      if consec >= 3:
        status = "RepeatedFormatError"
        addExit(messages, status, submission)
    else:
      consec = 0
    saveTraj(cfg.outputPath, messages, cfg, nCalls, cost, status, submission)
  saveTraj(cfg.outputPath, messages, cfg, nCalls, cost, status, submission)
  (status, submission)

proc nextVal(args: seq[string], i: var int, opt: string): string =
  if i + 1 >= args.len:
    stderr.writeLine("mini-nim-agent: missing value for ", opt)
    quit(1)
  inc i
  args[i]

proc numberOption(value, name: string, minimum: int): int =
  try:
    result = parseInt(value)
    if result >= minimum:
      return
  except ValueError:
    discard
  stderr.writeLine("mini-nim-agent: ", name, " must be an integer >= ", minimum, ": ", value)
  quit(1)

proc parseArgs(): tuple[cfg: Config, task: string] =
  var cfg = Config(stepLimit: 0, cmdTimeout: 120, outputPath: "mini-nim-agent.traj.json", mirror: true)
  var task = ""
  var pos: seq[string] = @[]
  let args = commandLineParams()
  var i = 0
  while not (i >= args.len):
    let a = args[i]
    if a == "--model" or a == "-m": cfg.modelName = nextVal(args, i, a)
    elif a.startsWith("--model="): cfg.modelName = a[8 .. ^1]
    elif a == "--base-url": cfg.baseUrl = nextVal(args, i, a)
    elif a.startsWith("--base-url="): cfg.baseUrl = a[11 .. ^1]
    elif a == "--api-key": cfg.apiKey = nextVal(args, i, a)
    elif a.startsWith("--api-key="): cfg.apiKey = a[10 .. ^1]
    elif a == "--task" or a == "-t": task = nextVal(args, i, a)
    elif a.startsWith("--task="): task = a[7 .. ^1]
    elif a == "--output" or a == "-o": cfg.outputPath = nextVal(args, i, a)
    elif a.startsWith("--output="): cfg.outputPath = a[9 .. ^1]
    elif a == "--step-limit": cfg.stepLimit = numberOption(nextVal(args, i, a), a, 0)
    elif a.startsWith("--step-limit="): cfg.stepLimit = numberOption(a[13 .. ^1], "--step-limit", 0)
    elif a == "--cmd-timeout": cfg.cmdTimeout = numberOption(nextVal(args, i, a), a, 1)
    elif a.startsWith("--cmd-timeout="): cfg.cmdTimeout = numberOption(a[14 .. ^1], "--cmd-timeout", 1)
    elif a == "--no-live": cfg.mirror = false
    elif a == "--attach": cfg.attachOnly = true
    elif a == "-h" or a == "--help":
      echo usageText
      quit(0)
    elif a.startsWith("-"):
      stderr.writeLine("mini-nim-agent: unknown option ", a)
      quit(1)
    else:
      pos.add(a)
    inc i
  if task.len == 0 and pos.len > 0:
    task = pos.join(" ")
  if cfg.modelName.len == 0:
    cfg.modelName = getEnv("MINI_NIM_AGENT_MODEL")
  if cfg.baseUrl.len == 0:
    cfg.baseUrl = getEnv("MINI_NIM_AGENT_BASE_URL")
  (cfg, task)

when isMainModule:
  var (cfg, task) = parseArgs()
  let env = Env(masterFd: -1, pid: 0.Pid, timeoutSec: cfg.cmdTimeout, mirror: cfg.mirror)
  if cfg.attachOnly:
    discard rawStdin()
    takeover(env)
    restoreStdin()
    quit(0)
  let canPrompt = isatty(0.cint) == 1 and isatty(1.cint) == 1
  if not canPrompt and task.len == 0:
    stderr.writeLine("mini-nim-agent: no task given (use --task or a positional argument)")
    quit(1)
  if not configureProvider(cfg, canPrompt):
    stderr.writeLine("mini-nim-agent: no provider selected")
    quit(1)
  if task.len == 0 and canPrompt:
    stderr.writeLine("Enter a task, /key to set an API key, or /help for setup commands.")
    while task.len == 0:
      let input = prompt("Task> ")
      case input
      of "":
        stderr.writeLine("mini-nim-agent: no task given")
        quit(1)
      of "/key":
        cfg.apiKey = promptSecret()
        stderr.writeLine(if cfg.apiKey.len > 0: "API key set for this run." else: "No API key set.")
      of "/help":
        stderr.writeLine("/key  Set an API key for this run (not saved)\n/help Show setup commands\n/quit Exit")
      of "/quit":
        quit(0)
      else:
        task = input
  if cfg.modelName.len == 0:
    cfg.modelName = chooseModel(cfg)
    if cfg.modelName.len == 0:
      stderr.writeLine("mini-nim-agent: no model selected")
      quit(1)
  let interactive = rawStdin()
  if interactive:
    echo "[mini-nim-agent] press t to take over between steps (Ctrl-] to return)"
  var status, submission: string
  try:
    (status, submission) = runAgent(cfg, env, task, interactive)
  finally:
    restoreStdin()
    if env.masterFd >= 0:
      discard kill(env.pid, SIGHUP)
      discard close(env.masterFd)
  echo "mini-nim-agent exit: ", status, " (trajectory: ", cfg.outputPath, ")"
  if submission.len > 0:
    echo submission
  quit(if status == "Submitted": 0 else: 1)
