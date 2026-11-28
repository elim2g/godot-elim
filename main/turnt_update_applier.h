// <ELIM> TURNT self-installing update: whole file.

#pragma once

// The game downloads a new build into a staging folder, writes update_plan.json
// beside the staged executable and starts it with
//
//   --apply-update --target <install folder> --wait-pid <pid of the old game>
//
// That run copies the staged files into the install folder as <file>.new, swaps
// each one in (the old file becomes <file>.old), starts the installed game and
// watches it. If the new game dies before it reports the main menu, the old
// files are put back and the old game is started.
//
// Every step is recorded in turnt_update_journal.json in the install folder. A
// boot that finds an unfinished journal finishes the swap, and a swapped build
// that never reaches the main menu in several boots is rolled back.

// Returns true when this process applied, finished or rolled back an update and
// must exit instead of booting the game.
bool turnt_update_run(int p_argc, char *p_argv[]);

// </ELIM>
