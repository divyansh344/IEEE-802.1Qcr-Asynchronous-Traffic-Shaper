"""Figures for the report from the CSV/JSON files of the experiments (run on the PC).

    python plot_results.py <results_dir> [figure_dir]
    (needs numpy + matplotlib; E1: the e1_hw.csv of run_e1.py, if it is in <results_dir>)
"""
import csv
import glob
import json
import os
import sys

import matplotlib
matplotlib.use('Agg')
import matplotlib.pyplot as plt


def load(path):
    rows = []
    with open(path) as fh:
        for r in csv.DictReader(fh):
            rows.append({k: (int(v) if v not in ('', None) else None) for k, v in r.items()})
    return rows


def summ(d, tag):
    p = os.path.join(d, tag + '_summary.json')
    return json.load(open(p)) if os.path.exists(p) else None


def save(fig, out, name):
    fig.tight_layout()
    fig.savefig(os.path.join(out, name + '.png'), dpi=150)
    fig.savefig(os.path.join(out, name + '.pdf'))
    plt.close(fig)
    print('  wrote', name)


def fig_e2(d, out):
    s = summ(d, 'E2')
    if not s:
        return
    fig, ax = plt.subplots(1, 2, figsize=(11, 4))
    for item, color in zip(s, ('tab:blue', 'tab:red')):
        rows = sorted([r for r in load(os.path.join(d, item['name'] + '.csv')) if not r['drop']],
                      key=lambda r: r['elig'])
        t0 = rows[0]['elig']
        t = [(r['elig'] - t0) / 1e3 for r in rows]
        cum, c = [], 0
        for r in rows:
            c += r['len']
            cum.append(c)
        ax[0].step(t, cum, where='post', color=color, label='measured eligible bytes, CBS %d B' % item['cbs'])
        ax[0].plot(t, [item['cbs'] + item['cir'] / 8000.0 * x * 1e3 for x in t], '--', color=color,
                   label='CBS + CIR*t')
        gaps = [(b['elig'] - a['elig']) / 1e3 for a, b in zip(rows, rows[1:])]
        ax[1].plot(range(1, len(gaps) + 1), gaps, 'o-', ms=3, color=color, label='CBS %d B' % item['cbs'])
    ax[0].set_xlabel('time since first eligible frame (us)')
    ax[0].set_ylabel('cumulative eligible bytes')
    ax[0].set_title('E2: shaping curve (CIR 100 Mbit/s, 1000 B frames)')
    ax[0].legend(fontsize=7)
    ax[0].grid(alpha=.3)
    ax[1].set_xlabel('frame index')
    ax[1].set_ylabel('eligibility gap to previous frame (us)')
    ax[1].set_title('E2: spacing (80 us in steady state)')
    ax[1].legend()
    ax[1].grid(alpha=.3)
    save(fig, out, 'E2_shaping_curve')


def fig_e3(d, out):
    s = summ(d, 'E3')
    if not s:
        return
    fig, ax = plt.subplots(1, 2, figsize=(11, 4))
    cbs_vals = sorted({i['cbs'] for i in s})
    for cbs in cbs_vals:
        pts = sorted([(i['cir'], i['rate_mbps'], i['burst_bytes']) for i in s if i['cbs'] == cbs])
        ax[0].plot([p[0] for p in pts], [p[1] for p in pts], 'o-', label='CBS %d B' % cbs)
    cirs = sorted({i['cir'] for i in s})
    ax[0].plot(cirs, cirs, 'k--', label='ideal (= CIR)')
    ax[0].set_xlabel('CIR (Mbit/s)')
    ax[0].set_ylabel('measured long-term rate (Mbit/s)')
    ax[0].set_title('E3: measured rate vs CIR')
    ax[0].legend()
    ax[0].grid(alpha=.3)
    for cir in cirs:
        pts = sorted([(i['cbs'], i['burst_bytes']) for i in s if i['cir'] == cir])
        ax[1].plot([p[0] for p in pts], [p[1] for p in pts], 'o-', label='CIR %d Mbit/s' % cir)
    ax[1].plot(cbs_vals, [(c // 1000) * 1000 for c in cbs_vals], 'k--', label='floor(CBS/1000)*1000')
    ax[1].set_xlabel('CBS (bytes)')
    ax[1].set_ylabel('bytes sent without delay (burst)')
    ax[1].set_title('E3: burst size vs CBS')
    ax[1].legend(fontsize=7)
    ax[1].grid(alpha=.3)
    save(fig, out, 'E3_cir_cbs_sweep')


def fig_e4(d, out):
    s = summ(d, 'E4')
    if not s:
        return
    s = sorted(s, key=lambda i: i['maxres_us'])
    x = sorted({i['maxres_us'] for i in s})
    fig, ax = plt.subplots(1, 2, figsize=(11, 4))
    for off in sorted({i.get('offered_mbps', 150) for i in s}):
        sub = [i for i in s if i.get('offered_mbps', 150) == off]
        ax[0].plot([i['maxres_us'] for i in sub], [i['drop_ratio'] * 100 for i in sub], 'o-',
                   label='offered %d Mbit/s (CIR 100)' % off)
        ax[1].plot([i['maxres_us'] for i in sub], [i['max_held_ns'] / 1e3 for i in sub], 'o-',
                   label='max held time, offered %d Mbit/s' % off)
    ax[0].set_xlabel('MaxResidenceTime (us)')
    ax[0].set_ylabel('dropped frames (%)')
    ax[0].set_title('E4: drop ratio vs MaxResidenceTime')
    ax[0].legend()
    ax[0].grid(alpha=.3)
    ax[1].plot(x, x, 'k--', label='MaxResidenceTime')
    ax[1].set_xlabel('MaxResidenceTime (us)')
    ax[1].set_ylabel('held time (us)')
    ax[1].set_title('E4: held time never exceeds the limit')
    ax[1].legend()
    ax[1].grid(alpha=.3)
    save(fig, out, 'E4_maxres')


def fig_e5(d, out):
    s = summ(d, 'E5')
    if not s:
        return
    fig, ax = plt.subplots(1, len(s), figsize=(4.2 * len(s), 4), sharey=True)
    colors = ['tab:blue', 'tab:orange', 'tab:green', 'tab:red']
    for a, item in zip(ax, s):
        rows = sorted(load(os.path.join(d, item['name'] + '.csv')), key=lambda r: r['arr'])
        for f in range(4):
            fr = [r for r in rows if r['flow'] == f]
            a.plot([r['arr'] / 1e3 for r in fr], [r['elig'] / 1e3 for r in fr], 'o-', ms=3,
                   color=colors[f], label='flow %d' % f)
        lim = [min(r['arr'] for r in rows) / 1e3, max(r['elig'] for r in rows) / 1e3]
        a.plot(lim, lim, 'k:', lw=.8)
        a.set_title('groups %s\neligibility overtakes: %d' % (item['groups'], item['eligibility_overtakes']),
                    fontsize=9)
        a.set_xlabel('arrival (us)')
        a.grid(alpha=.3)
    ax[0].set_ylabel('eligibility time (us)')
    ax[0].legend(fontsize=7)
    save(fig, out, 'E5_groups')


def fig_e6(d, out):
    s = summ(d, 'E6')
    if not s:
        return
    rows = load(os.path.join(d, s[0]['name'] + '.csv'))
    fig, ax = plt.subplots(1, 2, figsize=(11, 4))
    for c, color in zip((3, 2, 1, 0), ('tab:red', 'tab:orange', 'tab:green', 'tab:blue')):
        w = [(r['start'] - r['elig']) / 1e3 for r in rows if r['cls'] == c and not r['drop']]
        l = [(r['start'] - r['arr']) / 1e3 for r in rows if r['cls'] == c and not r['drop']]
        ax[0].hist(w, bins=40, alpha=.55, color=color, label='class %d' % c)
        ax[1].hist(l, bins=40, alpha=.55, color=color, label='class %d' % c)
    ax[0].set_yscale('log')
    ax[1].set_yscale('log')
    ax[0].set_xlabel('wait after becoming eligible (us)  [strict priority]')
    ax[1].set_xlabel('arrival to transmission start (us)  [includes ATS holding]')
    for a in ax:
        a.set_ylabel('frames')
        a.legend()
        a.grid(alpha=.3)
    ax[0].set_title('E6: queueing delay per class')
    ax[1].set_title('E6: total latency per class')
    save(fig, out, 'E6_latency_per_class')


def fig_e7(d, out):
    s = summ(d, 'E7')
    if not s:
        return
    fig, ax = plt.subplots(1, 2, figsize=(11, 4))
    for item in s:
        rows = load(os.path.join(d, item['name'] + '.csv'))
        held = sorted((r['elig'] - r['arr']) / 1e3 for r in rows if not r['drop'])
        ax[0].plot(held, [(i + 1) / len(held) for i in range(len(held))],
                   label='seed %d (%d dropped)' % (item['seed'], item['dropped']))
    ax[0].set_xscale('symlog', linthresh=1)
    ax[0].set_xlabel('held time (us)')
    ax[0].set_ylabel('CDF')
    ax[0].set_title('E7: random traffic, held time of sent frames')
    ax[0].legend()
    ax[0].grid(alpha=.3)
    ax[1].bar([str(i['seed']) for i in s], [i['match_pct'] for i in s])
    ax[1].set_ylim(0, 105)
    ax[1].set_xlabel('seed')
    ax[1].set_ylabel('hardware = golden model (%)')
    ax[1].set_title('E7: eligibility and drop match, %d frames per seed' % s[0]['frames'])
    save(fig, out, 'E7_random_vs_golden')


def fig_e8(d, out):
    s = summ(d, 'E8')
    if not s:
        return
    fig, ax = plt.subplots(1, 2, figsize=(11, 4))
    for cls, name in ((0, 'class 0 (not shaped)'), (3, 'class 3 (ATS)')):
        pts = sorted([(i['length'], i['latency_min_ns'], i['latency_median_ns'], i['egress_gbps'])
                      for i in s if i['cls'] == cls])
        l, = ax[0].plot([p[0] for p in pts], [p[1] for p in pts], 'o-', label=name + ': minimum = pipeline delay')
        ax[0].plot([p[0] for p in pts], [p[2] for p in pts], 's--', color=l.get_color(), alpha=.6,
                   label=name + ': median (includes FIFO queueing in the burst)')
        ax[1].plot([p[0] for p in pts], [p[3] for p in pts], 'o-', label=name)
    ax[0].set_xlabel('frame length (B)')
    ax[0].set_ylabel('arrival to first beat on m_axis (ns)')
    ax[0].set_yscale('log')
    ax[0].set_title('E8: processing delay (200 back-to-back frames)')
    ax[1].axhline(6.4, color='k', ls='--', label='64-bit bus at 100 MHz = 6.4 Gbit/s')
    ax[1].set_xlabel('frame length (B)')
    ax[1].set_ylabel('core egress throughput (Gbit/s)')
    ax[1].set_title('E8: throughput, link model off')
    for a in ax:
        a.legend(fontsize=8)
        a.grid(alpha=.3)
    save(fig, out, 'E8_latency_throughput')


def fig_e1(d, out):
    p = os.path.join(d, 'e1_hw.csv')
    if not os.path.exists(p):
        return
    rows = load(p)
    fig, ax = plt.subplots(figsize=(10, 4.5))
    colors = {0: 'tab:blue', 1: 'tab:green', 2: 'tab:orange', 3: 'tab:red'}
    for i, r in enumerate(sorted(rows, key=lambda r: r['seq'])):
        y = r['seq']
        ax.plot([r['arr'] / 1e3, r['elig'] / 1e3], [y, y], color='gray', lw=1)
        if r['drop']:
            ax.plot(r['arr'] / 1e3, y, 'kx')
        else:
            ax.barh(y, (r['end'] - r['start']) / 1e3, left=r['start'] / 1e3, height=.6, color=colors[r['cls']])
    ax.set_xlabel('time (us)')
    ax.set_ylabel('frame id')
    ax.set_title('E1 on hardware: arrival -> eligibility (grey), transmission (bar, class colour), drop (x)')
    save(fig, out, 'E1_hw_timeline')


if __name__ == '__main__':
    d = sys.argv[1] if len(sys.argv) > 1 else 'results'
    out = sys.argv[2] if len(sys.argv) > 2 else os.path.join(d, 'figures')
    os.makedirs(out, exist_ok=True)
    for fn in (fig_e1, fig_e2, fig_e3, fig_e4, fig_e5, fig_e6, fig_e7, fig_e8):
        fn(d, out)

