// <ELIM> TURNT hotfix pack: whole file.

#pragma once

// A hotfix is one cumulative patch pack in <user data>/hotfix/, mounted over the
// main pack before any script, autoload or cache is read from it.
//
//   hotfix.json   the hotfix's signed release record, exactly as downloaded
//   hotfix.pck    the pack
//   pending/      a newer hotfix, moved into place on the next boot
//   boot_pending  boots started with this hotfix that never reached the main menu
//   rejected      "<build> <level>" of a hotfix removed because it would not boot

// Mounts the hotfix when it matches the running build. Returns true when a pack
// was mounted, so the caller reloads the project settings from it.
bool turnt_hotfix_mount();

// Writes the outcome into the turnt/runtime/* project settings the game reads.
void turnt_hotfix_publish_state();

// </ELIM>
