// luci-app-fcc — shared state for fcc.paths.
//
// import links a module into the importer, while require() caches one instance
// per program. Both load styles call require("fcc.paths_state"), so the test
// overrides set on an imported fcc.paths also reach a require()-loaded
// controller (and its own import of fcc.paths).

return {
	libexec_override: null,
	cursor_override_set: false,
	cursor_override: null,
	cursor_cached: null
};
