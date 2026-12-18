#!/usr/bin/env python3
"""TPC-H 查询压测（从集群外经 FE NLB 连接，模拟真实客户端）。
  run.py power  [--rounds N]                  22 条查询串行跑 N 轮（第 1 轮冷缓存，之后热缓存），输出每条耗时
  run.py concurrency --clients C --seconds S   C 个并发客户端随机跑 22 条查询 S 秒，输出 QPS、P50/P95/P99、失败数
连接参数来自环境变量 SR_HOST / SR_PORT / SR_USER / SR_PASSWORD（密码不打印），库 tpch。
结果追加写到 --out（JSON 行）。"""
import argparse, json, os, random, statistics, threading, time, pathlib, pymysql
Q = {p.stem: p.read_text() for p in sorted((pathlib.Path(__file__).parent / 'queries').glob('q*.sql'))}
def conn():
    return pymysql.connect(host=os.environ['SR_HOST'], port=int(os.environ.get('SR_PORT', 9030)), user=os.environ['SR_USER'],
                           password=os.environ['SR_PASSWORD'], database='tpch', connect_timeout=5, read_timeout=900)
def run(c, name):
    t = time.time(); cur = c.cursor(); cur.execute(Q[name]); cur.fetchall(); return time.time() - t
ap = argparse.ArgumentParser(); ap.add_argument('mode'); ap.add_argument('--rounds', type=int, default=3)
ap.add_argument('--clients', type=int, default=16); ap.add_argument('--seconds', type=int, default=300)
ap.add_argument('--queries', default=','.join(Q)); ap.add_argument('--out', default='results.jsonl'); ap.add_argument('--tag', default='')
a = ap.parse_args(); names = a.queries.split(','); out = open(a.out, 'a', buffering=1)
if a.mode == 'power':
    c = conn()
    for r in range(1, a.rounds + 1):
        tot = 0
        for n in names:
            try: d = run(c, n); err = ''
            except Exception as e: d, err = None, str(e)[:200]
            tot += d or 0
            out.write(json.dumps({'tag': a.tag, 'mode': 'power', 'round': r, 'q': n, 'sec': d, 'err': err}) + '\n')
            print(f'round {r} {n} {d:.2f}s' if d is not None else f'round {r} {n} FAIL {err}', flush=True)
        print(f'round {r} total {tot:.1f}s', flush=True)
        out.write(json.dumps({'tag': a.tag, 'mode': 'power', 'round': r, 'q': 'total', 'sec': tot}) + '\n')
else:
    lat, fails, lock, stop = [], [], threading.Lock(), time.time() + a.seconds
    def worker(i):
        rnd = random.Random(i); c = None
        while time.time() < stop:
            n = rnd.choice(names)
            try:
                c = c or conn(); d = run(c, n)
                with lock: lat.append(d)
            except Exception as e:
                with lock: fails.append(str(e)[:120])
                try: c and c.close()
                except Exception: pass
                c = None; time.sleep(1)
    ts = [threading.Thread(target=worker, args=(i,)) for i in range(a.clients)]; t0 = time.time()
    [t.start() for t in ts]; [t.join() for t in ts]; el = time.time() - t0
    lat.sort(); pct = lambda p: lat[min(len(lat) - 1, int(len(lat) * p))] if lat else None
    res = {'tag': a.tag, 'mode': 'concurrency', 'clients': a.clients, 'seconds': round(el), 'done': len(lat), 'qps': round(len(lat) / el, 2),
           'p50': pct(.5), 'p95': pct(.95), 'p99': pct(.99), 'fail': len(fails), 'fail_samples': sorted(set(fails))[:5]}
    out.write(json.dumps(res) + '\n'); print(json.dumps(res, indent=1))
