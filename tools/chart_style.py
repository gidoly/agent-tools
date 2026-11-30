"""The palette and axis rules every chart of tools/ draws with (frame-chart.py, ab-chart.py), so one series keeps its
colour from chart to chart: the dataviz skill's reference palette, categorical slots 1-8 in their fixed order on the
light chart surface (validated: tools/README.md), text in ink, grids and axes recessive hairlines.
Scatter and strip forms hold 3 series at most (slots 1-3 pass every pair; a 4th puts yellow beside orange)."""

SERIES = ['#2a78d6', '#eb6834', '#1baf7a', '#eda100', '#e87ba4', '#008300', '#6250d6', '#e34948']
SURFACE, INK, MUTED, GRID = '#fcfcfb', '#1f1e1c', '#6b6a64', '#e4e3df'


def setup(plt):
    """matplotlib's defaults for our charts: the surface, text in ink, axes and ticks muted"""
    plt.rcParams.update({'font.size': 9, 'axes.edgecolor': GRID, 'axes.labelcolor': MUTED, 'xtick.color': MUTED,
                         'ytick.color': MUTED, 'text.color': INK, 'figure.facecolor': SURFACE,
                         'axes.facecolor': SURFACE})


def clean(ax):
    """a solid hairline grid behind the marks, no top or right spine"""
    ax.grid(True, color=GRID, linewidth=0.6)
    ax.set_axisbelow(True)
    for side in ('top', 'right'):
        ax.spines[side].set_visible(False)
