#!/usr/bin/env python3
"""并发写入压测：W 个写入线程经 FE Proxy NLB 做 Stream Load，每批 B 行，持续 S 秒（可和查询压测同时跑）。
  load_gen.py --writers 8 --batch 50000 --seconds 600
表 bench.events 不存在会创建（DUPLICATE KEY，按 event_time 分区前的简单表）。连接参数同 run.py，另需 SR_LOAD_HOST。"""
import argparse, json, os, random, threading, time, tempfile, subprocess, pymysql, string
ap = argparse.ArgumentParser(); ap.add_argument('--writers', type=int, default=8); ap.add_argument('--batch', type=int, default=50000)
ap.add_argument('--seconds', type=int, default=300); ap.add_argument('--out', default='results.jsonl'); ap.add_argument('--tag', default='')
a = ap.parse_args()
c = pymysql.connect(host=os.environ['SR_HOST'], port=9030, user=os.environ['SR_USER'], password=os.environ['SR_PASSWORD'], connect_timeout=5)
cur = c.cursor(); cur.execute('CREATE DATABASE IF NOT EXISTS bench')
cur.execute("""CREATE TABLE IF NOT EXISTS bench.events (event_time DATETIME NOT NULL, user_id BIGINT NOT NULL, event_type VARCHAR(16),
  amount DECIMAL(12,2), payload VARCHAR(200)) DUPLICATE KEY(event_time, user_id) DISTRIBUTED BY HASH(user_id) BUCKETS 48""")
c.close()
fd, cfg = tempfile.mkstemp(suffix='.cfg'); os.write(fd, ('user = "%s:%s"\n' % (os.environ['SR_USER'], os.environ['SR_PASSWORD'])).encode()); os.close(fd)
stop = time.time() + a.seconds; lock = threading.Lock(); st = {'rows': 0, 'ok': 0, 'fail': 0, 'lat': [], 'err': []}
pay = ''.join(random.choice(string.ascii_letters) for _ in range(150))
def writer(i):
    n = 0
    while time.time() < stop:
        n += 1; ts = time.strftime('%Y-%m-%d %H:%M:%S')
        data = ''.join(f'{ts}\t{random.randint(1, 10**9)}\tclick\t{random.random()*100:.2f}\t{pay}\n' for _ in range(a.batch))
        t = time.time()
        r = subprocess.run(['curl', '-sS', '-m', '120', '-K', cfg, '-H', 'Expect: 100-continue', '-H', f'label:lg-{i}-{int(t*1000)}-{n}',
                            '-XPUT', '--data-binary', '@-', f"http://{os.environ['SR_LOAD_HOST']}:8080/api/bench/events/_stream_load"],
                           input=data, capture_output=True, text=True)
        d = time.time() - t
        try: ok = json.loads(r.stdout)['Status'] == 'Success'
        except Exception: ok = False
        with lock:
            if ok: st['ok'] += 1; st['rows'] += a.batch; st['lat'].append(d)
            else: st['fail'] += 1; st['err'].append((r.stdout or r.stderr)[:120])
ts = [threading.Thread(target=writer, args=(i,)) for i in range(a.writers)]; t0 = time.time()
[t.start() for t in ts]; [t.join() for t in ts]; el = time.time() - t0; os.remove(cfg)
lat = sorted(st['lat']); res = {'tag': a.tag, 'mode': 'load', 'writers': a.writers, 'batch': a.batch, 'seconds': round(el), 'rows': st['rows'],
       'rows_per_sec': round(st['rows'] / el), 'loads_ok': st['ok'], 'loads_fail': st['fail'],
       'p50': lat[len(lat)//2] if lat else None, 'p99': lat[int(len(lat)*.99)] if lat else None, 'err_samples': sorted(set(st['err']))[:3]}
open(a.out, 'a').write(json.dumps(res) + '\n'); print(json.dumps(res, indent=1))
