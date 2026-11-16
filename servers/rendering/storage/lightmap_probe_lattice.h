/**************************************************************************/
/*  lightmap_probe_lattice.h                                              */
/**************************************************************************/
/*                         This file is part of:                          */
/*                             GODOT ENGINE                               */
/*                        https://godotengine.org                         */
/**************************************************************************/
/* Copyright (c) 2014-present Godot Engine contributors (see AUTHORS.md). */
/* Copyright (c) 2007-2014 Juan Linietsky, Ariel Manzur.                  */
/*                                                                        */
/* Permission is hereby granted, free of charge, to any person obtaining  */
/* a copy of this software and associated documentation files (the        */
/* "Software"), to deal in the Software without restriction, including    */
/* without limitation the rights to use, copy, modify, merge, publish,    */
/* distribute, sublicense, and/or sell copies of the Software, and to     */
/* permit persons to whom the Software is furnished to do so, subject to  */
/* the following conditions:                                              */
/*                                                                        */
/* The above copyright notice and this permission notice shall be         */
/* included in all copies or substantial portions of the Software.        */
/*                                                                        */
/* THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,        */
/* EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF     */
/* MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. */
/* IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY   */
/* CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,   */
/* TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE      */
/* SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.                 */
/**************************************************************************/

#pragma once

// <ELIM> Whole file. Lightmap probes held as a sparse lattice instead of a
// tetrahedral mesh under a BSP: nothing to build at bake time, and a lookup is
// a few hash probes. See RenderingServer::lightmap_set_probe_lattice.

#include "core/math/color.h"
#include "core/math/math_funcs.h"
#include "core/math/vector3.h"
#include "core/math/vector3i.h"
#include "core/templates/hash_map.h"
#include "core/variant/variant.h"

struct LightmapProbeLattice {
	// A probe may be one of every (1 << level) lattice points along each axis;
	// a lookup that finds too little at one level tries the next, coarser one.
	static constexpr int LEVEL_COUNT = 4;
	// The share of a cube's blend weight its present corners must hold for the
	// cube to be used while a coarser level is still to try.
	static constexpr float MIN_WEIGHT = 0.25f;
	static constexpr int SH_COEFFS = 9;
	// No lookup is made further than this many cells from the origin: a cell
	// coordinate is an int.
	static constexpr float MAX_CELL = 1.0e6f;

	Vector3 origin;
	float spacing = 0.0f; // 0: the probes are not a lattice.
	HashMap<Vector3i, int32_t> cells; // Lattice cell to probe index.

	bool is_set() const {
		return spacing > 0.0f && !cells.is_empty();
	}

	void set(const Vector3 &p_origin, float p_spacing, const PackedVector3Array &p_points) {
		origin = p_origin;
		spacing = p_spacing;
		rebuild(p_points);
	}

	// Maps every probe point to the lattice cell it sits on; of two on one
	// cell the first is kept.
	void rebuild(const PackedVector3Array &p_points) {
		cells.clear();
		if (spacing <= 0.0f) {
			return;
		}

		const Vector3 *points = p_points.ptr();
		for (int i = 0; i < p_points.size(); i++) {
			const Vector3 at = (points[i] - origin) / spacing;
			const Vector3i cell(Math::round(at.x), Math::round(at.y), Math::round(at.z));
			if (!cells.has(cell)) {
				cells.insert(cell, i);
			}
		}
	}

	// Blends the probes at the corners of the lattice cube around p_point by
	// its distance to each, over the corners that hold a probe: one inside a
	// wall holds none and drops out. r_sh is left untouched and false is
	// returned when no level has a probe at any corner.
	bool tap(const Color *p_point_sh, const Vector3 &p_point, Color *r_sh) const {
		const Vector3 at = (p_point - origin) / spacing;
		if (!at.is_finite() || Math::abs(at.x) > MAX_CELL || Math::abs(at.y) > MAX_CELL || Math::abs(at.z) > MAX_CELL) {
			return false;
		}

		for (int level = 0; level < LEVEL_COUNT; level++) {
			const int step = 1 << level;
			const Vector3i base(
					int(Math::floor(at.x / step)) * step,
					int(Math::floor(at.y / step)) * step,
					int(Math::floor(at.z / step)) * step);
			const Vector3 along = (at - Vector3(base)) / float(step);

			Color sum[SH_COEFFS];
			float weight_sum = 0.0f;
			for (int corner = 0; corner < 8; corner++) {
				const Vector3i offset(corner & 1, (corner >> 1) & 1, (corner >> 2) & 1);
				const float weight =
						(offset.x ? along.x : 1.0f - along.x) *
						(offset.y ? along.y : 1.0f - along.y) *
						(offset.z ? along.z : 1.0f - along.z);
				if (weight <= 0.0f) {
					continue;
				}

				const int32_t *index = cells.getptr(base + offset * step);
				if (!index) {
					continue;
				}

				const Color *sh = &p_point_sh[*index * SH_COEFFS];
				for (int c = 0; c < SH_COEFFS; c++) {
					sum[c] += sh[c] * weight;
				}
				weight_sum += weight;
			}

			const bool is_last = level == LEVEL_COUNT - 1;
			if (weight_sum >= MIN_WEIGHT || (is_last && weight_sum > 0.0f)) {
				for (int c = 0; c < SH_COEFFS; c++) {
					r_sh[c] = sum[c] / weight_sum;
				}
				return true;
			}
		}

		return false;
	}
};

// </ELIM>
