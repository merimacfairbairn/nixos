{self, ...}: {
  flake.modules.nixos.containers = let
    containers = with self.modules.nixos; [
      containerHomepage
      containerImmich
      containerKuma
      containerHomeassistant
      containerHoncho
    ];
  in
    {
      lib,
      config,
      ...
    }: {
      imports = containers;
    };
}
