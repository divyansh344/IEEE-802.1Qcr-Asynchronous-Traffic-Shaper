"""Run the experiments on the KR260 (PYNQ).  In a notebook cell (folder /root/jupyter_notebooks/ats/):

    from pynq import Overlay
    import run_experiments
    ol = Overlay('/root/jupyter_notebooks/ats/ats.bit')
    run_experiments.main(ol, ['E2', 'E3'])          # or main(ol) = E2..E8

or from a shell on the board:  sudo python3 run_experiments.py E2 E3
Results (CSV per run + <tag>_summary.json) go to ./results/ ; copy that folder to the PC for plotting.
"""
import sys
from pynq import Overlay
from ats_driver import ATS
import ats_exp


def main(ol, which=None, out='results'):
    ats = ATS(ol.ats_axi_0, ol.axi_dma_0)
    return ats_exp.run_all(ats, which, out)


if __name__ == '__main__':
    ol = Overlay('/root/jupyter_notebooks/ats/ats.bit')
    main(ol, sys.argv[1:] or None)

