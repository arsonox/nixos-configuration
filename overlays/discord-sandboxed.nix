{
  ...
}:

{
  nixpkgs.overlays = [
    (final: prev: {
      discord-sandboxed = final.callPackage ../packages/discord-sandboxed.nix { };
    })
  ];
}
