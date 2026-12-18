#!/usr/bin/env python3
"""FE 元数据压力：建 T 张表，每张 P 个分区、B 个分桶（tablet 数 = T*P*B），测 FE 内存、checkpoint、备份、重启/切主耗时。
  meta_stress.py create --tables 200 --partitions 100 --buckets 8
  meta_stress.py drop
连接参数同 run.py（SR_HOST/SR_USER/SR_PASSWORD）。表在库 meta_stress 里。"""
import argparse, os, time, datetime, pymysql, concurrent.futures as cf
ap = argparse.ArgumentParser(); ap.add_argument('mode'); ap.add_argument('--tables', type=int, default=200)
ap.add_argument('--partitions', type=int, default=100); ap.add_argument('--buckets', type=int, default=8); ap.add_argument('--parallel', type=int, default=8)
a = ap.parse_args()
def conn(): return pymysql.connect(host=os.environ['SR_HOST'], port=9030, user=os.environ['SR_USER'], password=os.environ['SR_PASSWORD'], connect_timeout=5, read_timeout=600, autocommit=True)
c = conn(); cur = c.cursor()
if a.mode == 'drop':
    cur.execute('DROP DATABASE IF EXISTS meta_stress FORCE'); print('dropped'); raise SystemExit
cur.execute('CREATE DATABASE IF NOT EXISTS meta_stress')
d0 = datetime.date(2024, 1, 1)
parts = ','.join(f"PARTITION p{i} VALUES [('{d0 + datetime.timedelta(i)}'), ('{d0 + datetime.timedelta(i + 1)}'))" for i in range(a.partitions))
def mk(i):
    cc = conn(); k = cc.cursor(); t = time.time()
    k.execute(f"""CREATE TABLE IF NOT EXISTS meta_stress.t{i:04d} (dt DATE NOT NULL, id BIGINT NOT NULL, v VARCHAR(32))
      DUPLICATE KEY(dt, id) PARTITION BY RANGE(dt) ({parts}) DISTRIBUTED BY HASH(id) BUCKETS {a.buckets}""")
    k.execute(f"INSERT INTO meta_stress.t{i:04d} VALUES ('{d0}', {i}, 'x')"); cc.close(); return time.time() - t
t0 = time.time(); ds = []
with cf.ThreadPoolExecutor(a.parallel) as ex:
    for j, d in enumerate(ex.map(mk, range(a.tables)), 1):
        ds.append(d)
        if j % 20 == 0: print(f'{j}/{a.tables} tables, {time.time()-t0:.0f}s', flush=True)
print(f'created {a.tables} tables x {a.partitions} partitions x {a.buckets} buckets = {a.tables*a.partitions*a.buckets} tablets in {time.time()-t0:.0f}s (avg {sum(ds)/len(ds):.1f}s per table)')
