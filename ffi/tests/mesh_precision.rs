//! Single-origin f32 packing: which collapsed triangles are tolerated.
use stepfast::mesh::Mesh;

fn pack(second_triangle: [f64; 9]) -> Result<Mesh, stepfast::mesh::MeshError> {
    let mut positions = vec![-100., 0., 0., -100., 1., 0., -99., 0., 0.];
    positions.extend(second_triangle);
    Mesh::from_world(&positions, &[1.; 18], &[0.5; 24], &[0, 1, 2, 3, 4, 5])
}

#[test]
fn tolerates_sliver_flattened_within_packing_error() {
    // 0.2 long and 2e-6 tall, 100 from the packing origin: f32 keeps the
    // length but cannot represent the height.
    let mesh = pack([100., 0., 0., 100., 0.2, 0., 100. + 2e-6, 0.1, 0.]).unwrap();
    assert_eq!(mesh.vertices[5].position[0], mesh.vertices[3].position[0]);
    assert!(mesh.max_position_error <= 2e-6);
}

#[test]
fn refuses_well_shaped_triangle_collapsed_to_a_point() {
    // A unit triangle 1e12 away loses all three edges, not just its height.
    let error = pack([1e12, 0., 0., 1e12 + 1., 0., 0., 1e12, 1., 0.]).unwrap_err();
    assert!(error.0.contains("collapses"));
}
