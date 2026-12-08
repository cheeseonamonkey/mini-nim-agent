## nimagent: minimal shell-based SWE agent with a persistent PTY.
## The terminal can be taken over between agent requests or with --attach.

import std/[httpclient, json, os, posix, strutils, times]
import posix/termios
import ngum/menu

proc forkpty(m: var cint, n: cstring, t: pointer, w: pointer): Pid
  {.importc: "forkpty", header: "\"pty.h\"", sideEffect.}
var environ {.importc: "environ".}: cstringArray
var TIOCSWINSZ {.importc: "TIOCSWINSZ", header: "\"sys/ioctl.h\"".}: culong

const
  rcMarker = "__NIMAGENT_RC__"
  sentinel = "COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT"
  usageText = "usage: nimagent [--model M] [--base-url U] [--api-key K] [-o out] (-t task | task...) | --attach\n" &
    "env: NIMAGENT_MODEL NIMAGENT_BASE_URL NIMAGENT_API_KEY OPENROUTER_API_KEY KILO_API_KEY\n" &
    "     OPENCODE_ZEN_API_KEY OPENCODE_GO_API_KEY OPENCODE_API_KEY OPENAI_API_KEY\n" &
    "opts: -m/--model -t/--task -o/--output --base-url --api-key --step-limit N\n" &
    "      --cmd-timeout S --no-live --attach -h/--help (long value options also accept =value)"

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
  var argv = @["/bin/sh".cstring, nil.cstring]
  var master: cint = -1
  let pid = forkpty(master, nil, nil, nil)
  if pid == 0:
    discard execve("/bin/sh".cstring, cast[cstringArray](addr argv[0]),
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
  let script = command & "\necho " & rcMarker & "$?\n"
  var buf: array[8192, char]
  var outp = ""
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
        if e.mirror:
          discard write(1.cint, addr buf[0], n.int)
      else:
        break
    let mi = outp.find(rcMarker)
    if mi > -1:
      var j = mi + rcMarker.len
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
  let hint = "\r\n[nimagent tty: Ctrl-] back to agent]\r\n"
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
    stderr.writeLine("nimagent: no model given; use --model or NIMAGENT_MODEL in non-interactive sessions")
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
    stderr.writeLine("nimagent: could not load models: ", e.msg, "; enter a model ID manually")
  let selected = newMenu("Choose a model", choices).run(pageSize = 12)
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
  client.headers = headers
  var lastErr = ""
  for attempt in 0 .. 2:
    try:
      let resp = client.request(cfg.baseUrl & "/chat/completions", httpMethod = HttpPost, body = $body)
      if int(resp.code) >= 300:
        raise newException(ValueError, "HTTP " & $int(resp.code) & ": " & resp.body)
      let parsed = parseJson(resp.body)
      if not parsed{"error"}.isNil:
        raise newException(ValueError, $parsed["error"])
      return parsed
    except Exception as e:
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
  let root = %*{"trajectory_format": "nimagent-0.1", "info": {"exit_status": status, "submission": submission, "model_stats": {"instance_cost": cost, "api_calls": nCalls}, "config": {"model": cfg.modelName, "base_url": cfg.baseUrl}}, "messages": messages}
  try:
    writeFile(path, $root)
  except IOError as e:
    echo "nimagent: could not save trajectory: ", e.msg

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
              echo "[nimagent] agent resuming"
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
      stderr.writeLine("[nimagent] requesting model response (step ", nCalls, ")")
    var resp: JsonNode
    try:
      resp = queryModel(cfg, messages)
    except Exception as e:
      status = "ModelError"
      submission = e.msg
      addExit(messages, status, submission)
      break
    let usage = resp{"usage"}
    if not usage.isNil:
      cost += usage{"cost"}.getFloat(0.0)
    let msg = resp["choices"][0]["message"]
    messages.add(msg)
    let tcs = msg{"tool_calls"}
    let calls = if tcs.isNil or tcs.kind == JNull: @[] else: tcs.getElems()
    var fmtErr = ""
    if calls.len == 0:
      fmtErr = "no tool call in response"
    else:
      for tc in calls:
        let fnNode = tc{"function"}
        let name = fnNode{"name"}.getStr("")
        var command = ""
        try:
          command = parseJson(fnNode{"arguments"}.getStr("")){"command"}.getStr("")
        except Exception:
          command = ""
        if name != "bash" or command.len == 0:
          fmtErr = "bad tool call"
          break
        let res = exec(env, command)
        if res.submitted:
          status = "Submitted"
          submission = res.submission
          addExit(messages, status, submission)
          break
        messages.add(%*{"role": "tool", "tool_call_id": tc{"id"}.getStr(""), "content": observation(res, cfg.cmdTimeout)})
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
    echo "nimagent: missing value for ", opt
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
  stderr.writeLine("nimagent: ", name, " must be an integer >= ", minimum, ": ", value)
  quit(1)

proc parseArgs(): tuple[cfg: Config, task: string] =
  var cfg = Config(stepLimit: 0, cmdTimeout: 120, outputPath: "nimagent.traj.json", mirror: true)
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
      echo "nimagent: unknown option ", a
      quit(1)
    else:
      pos.add(a)
    inc i
  if task.len == 0 and pos.len > 0:
    task = pos.join(" ")
  if cfg.modelName.len == 0:
    cfg.modelName = getEnv("NIMAGENT_MODEL")
  if cfg.apiKey.len == 0:
    cfg.apiKey = getEnv("NIMAGENT_API_KEY")
  if cfg.baseUrl.len == 0:
    cfg.baseUrl = getEnv("NIMAGENT_BASE_URL")
  const providers = [("OPENROUTER_API_KEY", "https://openrouter.ai/api/v1"), ("KILO_API_KEY", "https://api.kilo.ai/api/gateway"), ("OPENCODE_ZEN_API_KEY", "https://opencode.ai/zen/v1"), ("OPENCODE_GO_API_KEY", "https://opencode.ai/zen/go/v1"), ("OPENCODE_API_KEY", "https://opencode.ai/zen/v1"), ("OPENAI_API_KEY", "https://api.openai.com/v1")]
  for (k, u) in providers:
    let v = getEnv(k)
    if v.len > 0 and (cfg.baseUrl.len == 0 or cfg.baseUrl.strip(chars = {'/'}, leading = false) == u):
      if cfg.apiKey.len == 0: cfg.apiKey = v
      if cfg.baseUrl.len == 0: cfg.baseUrl = u
      break
  if cfg.baseUrl.len == 0:
    cfg.baseUrl = "https://api.openai.com/v1"
  while cfg.baseUrl.len > 1 and cfg.baseUrl.endsWith("/"):
    cfg.baseUrl = cfg.baseUrl[0 .. cfg.baseUrl.len - 2]
  (cfg, task)

when isMainModule:
  var (cfg, task) = parseArgs()
  let env = Env(masterFd: -1, pid: 0.Pid, timeoutSec: cfg.cmdTimeout, mirror: cfg.mirror)
  if cfg.attachOnly:
    discard rawStdin()
    takeover(env)
    restoreStdin()
    quit(0)
  if task.len == 0:
    echo "nimagent: no task given (use --task or a positional argument)"
    echo usageText
    quit(1)
  if cfg.modelName.len == 0:
    cfg.modelName = chooseModel(cfg)
    if cfg.modelName.len == 0:
      stderr.writeLine("nimagent: no model selected")
      quit(1)
  let interactive = rawStdin()
  if interactive:
    echo "[nimagent] press t to take over between steps (Ctrl-] to return)"
  let (status, submission) = runAgent(cfg, env, task, interactive)
  restoreStdin()
  if env.masterFd >= 0:
    discard kill(env.pid, SIGHUP)
    discard close(env.masterFd)
  echo "nimagent exit: ", status, " (trajectory: ", cfg.outputPath, ")"
  if submission.len > 0:
    echo submission
  quit(if status == "Submitted": 0 else: 1)
