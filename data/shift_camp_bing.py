#!/usr/bin/env python
'''*!*! Move the Bing footprints onto the lidar, and give them IDs and H3 cells for the app.

The correction comes from rubber_sheeting/coregister_bing.ipynb, which measured where Bing lies
compared with the 3DEP lidar and saved the result to rubber_sheeting/bing_shift.json. Bing's
offset depends on where a footprint is: Bing's source imagery was flown in north–south flight
strips, and within each strip the offset grows from west to east. So each footprint is moved by
the opposite of the offset at its own centroid. The note in the JSON file says how the offset is
worked out.

The IDs follow the layout of the other Camp building files (see
data/camp_buildings_lidar2018_overture2024.md), with b1b1 as the marker for Bing:

    0 + H3 res-11 cell (15 hex) | b1b1 | 12 hex from a hash of the geometry

Run from the repo root, in the geo environment (it has pyarrow; it also needs h3):
    python -s data/shift_camp_bing.py

Reads data/camp_bing_buildings.parquet (made by data/make_camp_bing.py) and writes
data/camp_bing_buildings_shifted.parquet.
'''

from __future__ import annotations

import hashlib
import json
from pathlib import Path

import geopandas as gpd
import h3
import numpy as np
import shapely

BING = Path('data/camp_bing_buildings.parquet')
SHIFT = Path('rubber_sheeting/bing_shift.json')
OUTPUT = Path('data/camp_bing_buildings_shifted.parquet')
H3_RESOLUTIONS = [5, 6, 7, 8, 9, 10]
# *!*! Characters 17–20 of a Bing building's ID. The other files use 0200 (Overture), 9999 (added by
# *!*! hand) and 11da (lidar).
BING_MARKER = 'b1b1'
# *!*! Footprints are rounded to this many degrees (about 1 cm), as the lidar buildings were, so every
# *!*! ID can be worked out again from the file.
PRECISION = 1e-7
COLUMNS = [
    'id', 'origin', 'bing_shift_east', 'bing_shift_north', 'bing_flight_strip',
    *[f'h3_r{resolution}' for resolution in H3_RESOLUTIONS],
    'geometry',
]


def read_shift(path: Path) -> dict:
    '''*!*! The correction, as the notebook saved it.'''
    return json.loads(path.read_text())


def bing_offset(saved: dict, x: np.ndarray, y: np.ndarray) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    '''*!*! Where Bing lies compared with the lidar at (x, y), in the file's CRS (m).

    Returns dx, dy and the flight strip, one value per point. The same as offset_from_file in the
    notebook: a seam lies at the seam of y's band if the file lists one, and at its fixed seam
    otherwise. A point's flight strip is the number of seams at or west of it, and dx comes from
    that strip's line. dy is the same everywhere.
    '''
    band_y = np.floor(y / saved['seam_band']) * saved['seam_band'] + saved['seam_band'] / 2
    flight_strip = np.zeros(len(x), dtype=int)
    for seam_number, fixed_seam in enumerate(saved['fixed_seams']):
        seam_at = {band['band_y']: band['x'] for band in saved['band_seams'][seam_number]}
        seam = np.array([seam_at.get(band, fixed_seam) for band in band_y])
        flight_strip += x >= seam
    intercepts = np.array(saved['intercepts'])
    slopes = np.array(saved['slopes'])
    dx = intercepts[flight_strip] + slopes[flight_strip] * (x - saved['x_ref']) / 1000
    return dx, np.full_like(dx, saved['dy']), flight_strip


def shift_footprints(bing: gpd.GeoDataFrame, saved: dict) -> gpd.GeoDataFrame:
    '''*!*! Bing moved onto the lidar, back in EPSG:4326, with how far each footprint moved.

    The move is done in the file's CRS (EPSG:6339, metres), where the correction was measured. The
    notebook took Bing from EPSG:4326 to EPSG:6339 in the same way, and going back to EPSG:4326 undoes
    that step exactly, so each footprint ends up moved by just the correction.
    '''
    metric = bing.to_crs(saved['crs'])
    centroids = metric.centroid
    dx, dy, flight_strip = bing_offset(saved, centroids.x.to_numpy(), centroids.y.to_numpy())
    moved = [shapely.affinity.translate(footprint, -x, -y) for footprint, x, y in zip(metric.geometry, dx, dy)]
    shifted = metric.set_geometry(gpd.GeoSeries(moved, index=metric.index, crs=metric.crs)).to_crs('EPSG:4326')
    shifted['bing_shift_east'] = np.round(-dx, 2)
    shifted['bing_shift_north'] = np.round(-dy, 2)
    shifted['bing_flight_strip'] = flight_strip
    return shifted


def round_geometry(geometry: gpd.GeoSeries) -> gpd.GeoSeries:
    '''*!*! The footprints rounded to PRECISION degrees and made valid, as in merge_camp_lidar.py.'''
    rounded = geometry.set_precision(PRECISION).make_valid()
    # *!*! set_precision leaves its grid on the geometry, and the representative point (ID, H3) would
    # *!*! be snapped to it too; the file won't hold the grid, so it is dropped here, through WKB.
    return gpd.GeoSeries.from_wkb(rounded.to_wkb(), index=geometry.index, crs=geometry.crs)


def make_id(geometry) -> str:
    '''*!*! An Overture-style ID from the geometry's location and shape, as in merge_camp_lidar.py.'''
    point = geometry.representative_point()
    cell = h3.latlng_to_cell(point.y, point.x, 11)
    tail = hashlib.sha1(geometry.wkb).hexdigest()[:12]
    return f'{cell:0>16}{BING_MARKER}{tail}'


def add_ids_and_h3(bing: gpd.GeoDataFrame) -> gpd.GeoDataFrame:
    '''*!*! Fill the id and h3_r* columns the same way the other Camp building files have them.'''
    bing = bing.copy()
    points = bing.geometry.representative_point()
    bing['id'] = [make_id(geometry) for geometry in bing.geometry]
    for resolution in H3_RESOLUTIONS:
        bing[f'h3_r{resolution}'] = [h3.latlng_to_cell(point.y, point.x, resolution) for point in points]
    return bing


def main() -> None:
    saved = read_shift(SHIFT)
    print(f'correction from {SHIFT}, made on {saved["made_on"]}')
    bing = gpd.read_parquet(BING)
    # *!*! The Bing shapefile gives every point a height of 0. The app's database only takes 2D
    # *!*! geometry, so the height is dropped before anything else (the IDs hash the 2D shape).
    bing['geometry'] = shapely.force_2d(bing.geometry.array)
    # *!*! As in the notebook, which measured the correction on valid footprints.
    bing['geometry'] = bing.make_valid()
    print(f'read {len(bing)} Bing footprints from {BING}')

    shifted = shift_footprints(bing, saved)
    shifted['geometry'] = round_geometry(shifted.geometry)
    kinds = shifted.geom_type.value_counts()
    if not set(kinds.index) <= {'Polygon', 'MultiPolygon'}:
        raise ValueError(f'Not only polygons after rounding: {kinds.to_dict()}')
    if shifted.has_z.any():
        raise ValueError(f'{shifted.has_z.sum()} footprints still have a Z coordinate')
    shifted['origin'] = 'bing'
    shifted = add_ids_and_h3(shifted)
    if shifted['id'].duplicated().any():
        raise ValueError(f'{shifted["id"].duplicated().sum()} duplicate IDs')

    for flight_strip, members in shifted.groupby('bing_flight_strip'):
        print(f'flight strip {flight_strip}: {len(members)} footprints, moved '
              f'{members["bing_shift_east"].min():+.2f} to {members["bing_shift_east"].max():+.2f} m east')
    print(f'all moved {saved["dy"] * -1:+.2f} m north')

    shifted[COLUMNS].to_parquet(OUTPUT, index=False)
    print(f'wrote {len(shifted)} footprints to {OUTPUT}')


if __name__ == '__main__':
    main()
