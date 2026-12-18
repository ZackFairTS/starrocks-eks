#!/usr/bin/env python3
"""把 S3 上的 TPC-H .tbl 文件用 INSERT ... SELECT FROM FILES() 导入（CN 直接并行读 S3，凭证走 IRSA）。
用法：load.py <s3 前缀，例如 s3://bucket/_bench/tpch100> [表名...]；SQL 通过 srctl 的 sql() 在 FE Pod 里执行。"""
import subprocess, sys, time
COLS = {
 'lineitem': 'l_orderkey,l_partkey,l_suppkey,l_linenumber,l_quantity,l_extendedprice,l_discount,l_tax,l_returnflag,l_linestatus,l_shipdate,l_commitdate,l_receiptdate,l_shipinstruct,l_shipmode,l_comment',
 'orders': 'o_orderkey,o_custkey,o_orderstatus,o_totalprice,o_orderdate,o_orderpriority,o_clerk,o_shippriority,o_comment',
 'partsupp': 'ps_partkey,ps_suppkey,ps_availqty,ps_supplycost,ps_comment',
 'part': 'p_partkey,p_name,p_mfgr,p_brand,p_type,p_size,p_container,p_retailprice,p_comment',
 'customer': 'c_custkey,c_name,c_address,c_nationkey,c_phone,c_acctbal,c_mktsegment,c_comment',
 'supplier': 's_suppkey,s_name,s_address,s_nationkey,s_phone,s_acctbal,s_comment',
 'nation': 'n_nationkey,n_name,n_regionkey,n_comment',
 'region': 'r_regionkey,r_name,r_comment'}
prefix = sys.argv[1].rstrip('/'); tables = sys.argv[2:] or list(COLS)
def sql(q):
    r = subprocess.run(['bash', '-c', 'cd "$(dirname "$0")/../.." && source scripts/lib.sh && sql "$1" -N -B', sys.argv[0], q], capture_output=True, text=True)
    if r.returncode: raise SystemExit(f'SQL failed: {r.stderr.strip()[:500]}')
    return r.stdout
for t in tables:
    cols = COLS[t].split(','); sel = ','.join(f'${i+1}' for i in range(len(cols)))
    q = (f"INSERT INTO tpch.{t} ({','.join(cols)}) SELECT {sel} FROM FILES('path'='{prefix}/{t}/*', 'format'='csv', "
         f"'csv.column_separator'='|', 'aws.s3.region'='ap-northeast-1', 'aws.s3.use_aws_sdk_default_behavior'='true')")
    t0 = time.time()
    sql(f"SET query_timeout=7200; {q}")
    n = sql(f"SELECT count(*) FROM tpch.{t}").strip()
    print(f'{t:9s} rows={n:>12s} {time.time()-t0:7.1f}s', flush=True)
