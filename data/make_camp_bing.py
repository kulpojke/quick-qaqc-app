#!/usr/bin/env python3
'''The Bing (Microsoft) building footprints where the WaldoAir Camp Fire mosaic has data, as GeoParquet.

    python data/make_camp_bing.py      (geo env)

Straight Bing buildings: no shift, no merging, all original columns, EPSG:4326 as delivered.

The data area: the mosaic has no nodata value, and its internal mask only marks the empty padding
of the tiles. The area outside the flights is black (0, 0, 0). So the data area is where a pixel
is not black in all three bands (and not masked), read from an overview (OVERVIEW times coarser
than full resolution, about 4.8 m pixels in EPSG:3857) and turned into polygons. Black pixels
inside the imagery (deep shadow) would leave holes, so holes are filled, and parts smaller than
MIN_PART are dropped. A building is kept if it touches the data area.

Writes data/camp_bing_buildings.parquet and data/camp_waldoair_data_area.parquet (the data area,
for checking).
'''
import os
from pathlib import Path

import pyproj
os.environ.setdefault('PROJ_DATA', pyproj.datadir.get_data_dir())  # GDAL does not find PROJ's database by itself

import geopandas as gpd  # noqa: E402
import rasterio  # noqa: E402
import shapely  # noqa: E402
from rasterio.features import shapes  # noqa: E402

HERE = Path(__file__).resolve().parent
COG = Path('/media/disk1/waldoair_campfire_cog/waldoair_campfire_web_v3.tif')  # georeferencing corrected
BING = HERE / 'BingBuildingsCA' / 'BingBuildingsCA.shp'  # all of California
OVERVIEW = 128
MIN_PART = 10_000  # m² (EPSG:3857 units): smaller patches of data are noise, not imagery


def data_area():
    '''The part of the mosaic that has data, as one (multi)polygon in the mosaic's CRS.'''
    with rasterio.open(COG) as src:
        shape = (src.height // OVERVIEW, src.width // OVERVIEW)
        rgb = src.read(out_shape=(src.count,) + shape)
        mask = src.dataset_mask(out_shape=shape)  # 0 only in the tiles' padding
        transform = src.transform * src.transform.scale(src.width / shape[1], src.height / shape[0])
        crs = src.crs
    has_data = ((rgb > 0).any(axis=0) & (mask > 0)).astype('uint8')
    parts = [shapely.geometry.shape(g) for g, v in shapes(has_data, mask=has_data > 0, transform=transform)]
    filled = [shapely.Polygon(p.exterior) for p in parts]  # without holes
    return gpd.GeoSeries([shapely.union_all([p for p in filled if p.area >= MIN_PART])], crs=crs)


def main():
    area = data_area()
    area.to_frame('geometry').to_parquet(HERE / 'camp_waldoair_data_area.parquet')
    area_4326 = area.to_crs('EPSG:4326')

    bing = gpd.read_file(BING, bbox=tuple(area_4326.total_bounds))  # only reads what lies in the box
    inside = bing[bing.intersects(area_4326.iloc[0])]
    inside.to_parquet(HERE / 'camp_bing_buildings.parquet', index=False)
    print(f'{len(bing):,} Bing buildings in the box, {len(inside):,} touch the data area')
    print(f'wrote {HERE / "camp_bing_buildings.parquet"}')


if __name__ == '__main__':
    main()
