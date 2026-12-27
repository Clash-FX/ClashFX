#!/usr/bin/env python3
"""How long does the core keep a proxy connection after the program closed its end?

Runs two mihomo processes (core and "node") and two target servers, all on
127.0.0.1 ports 42101-42131. Nothing leaves the machine and no system setting
changes. Results: docs/connection-close-investigation-2026-12-27.md

Usage: experiment-connection-close.py /path/to/mihomo   (needs openssl and lsof)
HOLD=200 SAMPLES=5,45,90 shows the ClashFX half-close limit taking effect.
"""
import socket, threading, time, subprocess, json, urllib.request, sys, struct, os, tempfile, concurrent.futures as cf
MIHOMO=os.path.abspath(sys.argv[1])
S=os.path.realpath(tempfile.mkdtemp(prefix="connection-close-"))
subprocess.run(["openssl","req","-x509","-newkey","rsa:2048","-nodes","-keyout",S+"/key.pem","-out",S+"/cert.pem","-days","1","-subj","/CN=localhost"],check=True,capture_output=True)
B=42100
TARGET_POLITE, TARGET_HOLD = B+1, B+2
HOLD=int(os.environ.get("HOLD","40"))  # seconds a "holding" target keeps a half-closed connection
SAMPLES=[int(x) for x in os.environ.get("SAMPLES","1,5,20,50").split(",")]
NODES={"ss":B+11,"vmess":B+12,"vmess-ws":B+13,"trojan":B+14}
target_open={TARGET_POLITE:0,TARGET_HOLD:0}; lk=threading.Lock()

def serve(port):
    s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind(("127.0.0.1",port)); s.listen(2048)
    def handle(c):
        with lk: target_open[port]+=1
        try:
            c.settimeout(HOLD)
            if c.recv(100):
                c.sendall(b"ok")
            while True:
                if not c.recv(100):
                    if port==TARGET_HOLD: time.sleep(HOLD)
                    break
        except OSError: pass
        finally:
            c.close()
            with lk: target_open[port]-=1
    while True:
        c,_=s.accept(); threading.Thread(target=handle,args=(c,),daemon=True).start()

def node_cfg():
    cert=f"certificate: {S}/cert.pem\n    private-key: {S}/key.pem"
    uid="b831381d-6324-4d53-ad4f-8cda48b30811"
    return f"""log-level: warning
mode: direct
allow-lan: false
external-controller: 127.0.0.1:{B+20}
listeners:
  - {{name: ss, type: shadowsocks, listen: 127.0.0.1, port: {NODES['ss']}, cipher: aes-128-gcm, password: labpass}}
  - {{name: vm, type: vmess, listen: 127.0.0.1, port: {NODES['vmess']}, users: [{{username: a, uuid: {uid}, alterId: 0}}]}}
  - {{name: vmws, type: vmess, listen: 127.0.0.1, port: {NODES['vmess-ws']}, ws-path: /ws, users: [{{username: a, uuid: {uid}, alterId: 0}}]}}
  - name: tj
    type: trojan
    listen: 127.0.0.1
    port: {NODES['trojan']}
    users: [{{username: a, password: labpass}}]
    {cert}
""", uid

def core_cfg(node,uid):
    p=NODES[node.split('+')[0]]
    d={"ss":f"type: ss, cipher: aes-128-gcm, password: labpass",
       "vmess":f"type: vmess, uuid: {uid}, alterId: 0, cipher: auto",
       "vmess-ws":f"type: vmess, uuid: {uid}, alterId: 0, cipher: auto, network: ws, ws-opts: {{path: /ws}}",
       "trojan":"type: trojan, password: labpass, skip-cert-verify: true, sni: localhost"}[node.split('+')[0]]
    if node.endswith("+smux"): d+=", smux: {enabled: true}"
    return f"""mixed-port: {B+30}
allow-lan: false
log-level: warning
mode: global
external-controller: 127.0.0.1:{B+31}
proxies:
  - {{name: n, server: 127.0.0.1, port: {p}, {d}}}
proxy-groups:
  - {{name: GLOBAL, type: select, proxies: [n]}}
"""

def start(name,cfg):
    d=f"{S}/run-{name}"; os.makedirs(d,exist_ok=True); open(d+"/config.yaml","w").write(cfg)
    return subprocess.Popen([MIHOMO,"-d",d],env={**os.environ,"SAFE_PATHS":S},stdout=open(d+"/log","w"),stderr=subprocess.STDOUT)

def wait(port):
    for _ in range(100):
        try: socket.create_connection(("127.0.0.1",port),0.2).close(); return
        except OSError: time.sleep(0.1)
    raise SystemExit(f"port {port} never opened")

def client(port,rst):
    c=socket.create_connection(("127.0.0.1",B+30),10); c.settimeout(10)
    c.sendall(f"CONNECT 127.0.0.1:{port} HTTP/1.1\r\nHost: x\r\n\r\n".encode())
    buf=b""
    while b"\r\n\r\n" not in buf: buf+=c.recv(100)
    c.sendall(b"ping")
    assert c.recv(10)==b"ok"
    if rst: c.setsockopt(socket.SOL_SOCKET,socket.SO_LINGER,struct.pack("ii",1,0))
    c.close()

def node_links(pid,nodeport):
    out=subprocess.run(["lsof","-nP","-a","-p",str(pid),f"-iTCP:{nodeport}"],capture_output=True,text=True).stdout
    states={}
    for l in out.splitlines()[1:]:
        st=l.rsplit("(",1)[-1].rstrip(")"); states[st]=states.get(st,0)+1
    return states

def tracked(): 
    return len(json.load(urllib.request.urlopen(f"http://127.0.0.1:{B+31}/connections")).get("connections") or [])

def main():
    for p in (TARGET_POLITE,TARGET_HOLD): threading.Thread(target=serve,args=(p,),daemon=True).start()
    ncfg,uid=node_cfg(); procs=[start("node",ncfg)]
    try:
        for p in NODES.values(): wait(p)
        for node in os.environ.get("NODES","ss,vmess,vmess-ws,trojan,ss+smux").split(","):
            core=start("core",core_cfg(node,uid)); procs.append(core); wait(B+30); wait(B+31)
            for label,port,rst in [("server closes on FIN / client FIN",TARGET_POLITE,False),
                                   ("server holds after FIN / client FIN",TARGET_HOLD,False),
                                   ("server holds after FIN / client RST",TARGET_HOLD,True)]:
                t0=time.time()
                with cf.ThreadPoolExecutor(20) as ex: list(ex.map(lambda _:client(port,rst),range(400)))
                took=time.time()-t0; end=time.time(); row=[]
                for at in SAMPLES:
                    time.sleep(max(0,end+at-time.time()))
                    ln=node_links(core.pid,NODES[node.split('+')[0]])
                    row.append(f"t+{at}s: tracked={tracked()} tcp_to_node={ln} target_open={target_open[port]}")
                print(f"[{node}] {label}: 400 conns in {took:.1f}s",flush=True)
                for r in row: print("    "+r,flush=True)
                time.sleep(max(0,end+HOLD+15-time.time()))
            core.terminate(); core.wait()
    finally:
        for p in procs:
            if p.poll() is None: p.terminate()
main()
