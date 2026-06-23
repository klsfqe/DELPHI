unit Claude.Register;

{
  Design-time registration for the Claude components.
  Adds TClaudeClient to the "Claude" tab of the Tool Palette.
}

interface

procedure Register;

implementation

uses
  System.Classes,
  Claude.Client;

procedure Register;
begin
  RegisterComponents('Claude', [TClaudeClient]);
end;

end.
