program ConsoleDemo;

{$APPTYPE CONSOLE}

{
  Minimal console demo for the TClaudeClient component.

  Set your API key in the ANTHROPIC_API_KEY environment variable before running:
      set ANTHROPIC_API_KEY=sk-ant-...

  Build from the IDE (add ..\source to the search path) or with dcc32:
      dcc32 -U..\source ConsoleDemo.dpr
}

uses
  System.SysUtils,
  Claude.Client in '..\source\Claude.Client.pas';

procedure StreamText(Sender: TObject; const Delta: string);
begin
  Write(Delta);
end;

procedure RunSingleShot(AClient: TClaudeClient);
var
  R: TClaudeResponse;
begin
  Writeln('--- Single request ---');
  R := AClient.SendMessage('In one sentence, what is Embarcadero Delphi?');
  if R.Success then
  begin
    Writeln(R.Text);
    Writeln(Format('[model=%s, stop=%s, in=%d, out=%d tokens]',
      [R.Model, R.StopReason, R.Usage.InputTokens, R.Usage.OutputTokens]));
  end
  else
    Writeln(Format('ERROR (%s): %s', [R.ErrorType, R.ErrorMessage]));
  Writeln;
end;

procedure RunStreaming(AClient: TClaudeClient);
var
  R: TClaudeResponse;
begin
  Writeln('--- Streaming request ---');
  AClient.OnStreamText := StreamText;
  R := AClient.SendStreaming('Write a haiku about Pascal programming.');
  Writeln;
  if not R.Success then
    Writeln(Format('ERROR (%s): %s', [R.ErrorType, R.ErrorMessage]));
  Writeln;
end;

procedure RunConversation(AClient: TClaudeClient);
begin
  Writeln('--- Multi-turn conversation ---');
  AClient.SystemPrompt := 'You are a terse assistant. Reply in under 20 words.';
  AClient.ClearConversation;
  Writeln('Q: My name is Ada.');
  Writeln('A: ' + AClient.Chat('My name is Ada.'));
  Writeln('Q: What is my name?');
  Writeln('A: ' + AClient.Chat('What is my name?'));
  Writeln;
end;

var
  Client: TClaudeClient;
begin
  try
    Client := TClaudeClient.Create(nil);
    try
      Client.APIKey := GetEnvironmentVariable('ANTHROPIC_API_KEY');
      if Client.APIKey = '' then
      begin
        Writeln('Please set the ANTHROPIC_API_KEY environment variable.');
        Halt(1);
      end;

      // Client.Model defaults to claude-opus-4-8.
      RunSingleShot(Client);
      RunStreaming(Client);
      RunConversation(Client);
    finally
      Client.Free;
    end;
  except
    on E: Exception do
      Writeln(E.ClassName, ': ', E.Message);
  end;

  Writeln('Done. Press Enter to exit.');
  Readln;
end.
