unit Claude.Client;

{
  Claude.Client - Anthropic Claude API component for Embarcadero Delphi.

  Tested target: Delphi 10.2 Tokyo (CompilerVersion 32) and later.
  Framework-agnostic: depends only on the RTL (System.* units), so the same
  TClaudeClient component works in both VCL and FireMonkey (FMX) applications.

  The component talks to the Messages API (POST /v1/messages) over raw HTTP via
  System.Net.HttpClient, because Anthropic does not ship an official Delphi SDK.

  Default model: claude-opus-4-8.
}

interface

uses
  System.Classes,
  System.SysUtils,
  System.Generics.Collections,
  System.JSON,
  System.Net.HttpClient,
  System.Net.URLClient;

const
  CLAUDE_DEFAULT_MODEL      = 'claude-opus-4-8';
  CLAUDE_DEFAULT_VERSION    = '2023-06-01';
  CLAUDE_DEFAULT_BASE_URL   = 'https://api.anthropic.com';
  CLAUDE_DEFAULT_MAX_TOKENS = 16000;
  CLAUDE_DEFAULT_TIMEOUT_MS = 600000;

type
  /// <summary>Role of a single message in a conversation.</summary>
  TClaudeRole = (crUser, crAssistant);

  /// <summary>A single turn in a conversation.</summary>
  TClaudeMessage = record
    Role: TClaudeRole;
    Content: string;
    class function Create(ARole: TClaudeRole; const AContent: string): TClaudeMessage; static;
  end;

  /// <summary>Token usage reported by the API.</summary>
  TClaudeUsage = record
    InputTokens: Integer;
    OutputTokens: Integer;
  end;

  /// <summary>Result of a request to the Messages API.</summary>
  TClaudeResponse = record
    Success: Boolean;
    Text: string;          // concatenated text content blocks
    StopReason: string;    // end_turn / max_tokens / refusal / tool_use ...
    Model: string;         // model that produced the response
    Usage: TClaudeUsage;
    StatusCode: Integer;   // HTTP status code
    RawJSON: string;       // raw response body
    ErrorType: string;     // populated when Success = False
    ErrorMessage: string;  // populated when Success = False
  end;

  /// <summary>Raised by the convenience helpers (Ask / Chat) on failure.</summary>
  EClaudeError = class(Exception)
  public
    ErrorType: string;
    StatusCode: Integer;
  end;

  /// <summary>Fired for each streamed text delta when streaming is used.</summary>
  TClaudeStreamTextEvent = procedure(Sender: TObject; const Delta: string) of object;

  TClaudeClient = class(TComponent)
  private
    FAPIKey: string;
    FModel: string;
    FMaxTokens: Integer;
    FSystemPrompt: string;
    FAnthropicVersion: string;
    FBaseURL: string;
    FTimeoutMS: Integer;
    FMessages: TList<TClaudeMessage>;
    FOnStreamText: TClaudeStreamTextEvent;
    // Working state used only while a streaming request is in flight.
    FStreamResult: TClaudeResponse;
    function GetMessageCount: Integer;
    function BuildBody(const AMessages: array of TClaudeMessage; AStream: Boolean): string;
    function CreateConfiguredClient: THTTPClient;
    function DoPost(const ABody: string; AReceiveStream: TStream): IHTTPResponse;
    function ParseResponse(const ABody: string; AStatusCode: Integer): TClaudeResponse;
    procedure HandleStreamLine(const ALine: string);
  protected
    function SnapshotConversation: TArray<TClaudeMessage>;
  public
    constructor Create(AOwner: TComponent); override;
    destructor Destroy; override;

    // --- Stateless calls (do not touch the stored conversation) ---

    /// <summary>Send a single user prompt and return the full response record.</summary>
    function SendMessage(const APrompt: string): TClaudeResponse;
    /// <summary>Send an explicit list of messages and return the response record.</summary>
    function SendMessages(const AMessages: array of TClaudeMessage): TClaudeResponse;
    /// <summary>Convenience: send one prompt, return only the text. Raises EClaudeError on failure.</summary>
    function Ask(const APrompt: string): string;

    // --- Stateful conversation (multi-turn) ---

    procedure AddUserMessage(const AContent: string);
    procedure AddAssistantMessage(const AContent: string);
    procedure ClearConversation;
    /// <summary>Send the stored conversation. On success the assistant reply is appended.</summary>
    function Send: TClaudeResponse;
    /// <summary>Add a user turn, send the whole conversation, append the reply, return its text.
    /// Raises EClaudeError on failure.</summary>
    function Chat(const APrompt: string): string;

    // --- Streaming ---

    /// <summary>Send a single prompt and stream the reply via OnStreamText.
    /// Returns the assembled response when complete.</summary>
    function SendStreaming(const APrompt: string): TClaudeResponse;

    property MessageCount: Integer read GetMessageCount;
  published
    /// <summary>Anthropic API key. Prefer loading from an environment variable at run time
    /// rather than persisting it in the .dfm/.fmx.</summary>
    property APIKey: string read FAPIKey write FAPIKey;
    property Model: string read FModel write FModel;
    property MaxTokens: Integer read FMaxTokens write FMaxTokens default CLAUDE_DEFAULT_MAX_TOKENS;
    property SystemPrompt: string read FSystemPrompt write FSystemPrompt;
    property AnthropicVersion: string read FAnthropicVersion write FAnthropicVersion;
    property BaseURL: string read FBaseURL write FBaseURL;
    property TimeoutMS: Integer read FTimeoutMS write FTimeoutMS default CLAUDE_DEFAULT_TIMEOUT_MS;
    property OnStreamText: TClaudeStreamTextEvent read FOnStreamText write FOnStreamText;
  end;

implementation

{ ------------------------------------------------------------------ }
{  JSON helpers                                                       }
{ ------------------------------------------------------------------ }

function JStr(AObj: TJSONObject; const AName: string): string;
var
  V: TJSONValue;
begin
  Result := '';
  if AObj = nil then
    Exit;
  V := AObj.GetValue(AName);
  if V <> nil then
    Result := V.Value;
end;

function JInt(AObj: TJSONObject; const AName: string): Integer;
var
  V: TJSONValue;
begin
  Result := 0;
  if AObj = nil then
    Exit;
  V := AObj.GetValue(AName);
  if V is TJSONNumber then
    Result := TJSONNumber(V).AsInt;
end;

function JObj(AParent: TJSONObject; const AName: string): TJSONObject;
var
  V: TJSONValue;
begin
  Result := nil;
  if AParent = nil then
    Exit;
  V := AParent.GetValue(AName);
  if V is TJSONObject then
    Result := TJSONObject(V);
end;

function RoleToStr(ARole: TClaudeRole): string;
begin
  if ARole = crAssistant then
    Result := 'assistant'
  else
    Result := 'user';
end;

{ ------------------------------------------------------------------ }
{  TClaudeSSEStream - parses Server-Sent Events as bytes arrive       }
{ ------------------------------------------------------------------ }

type
  TClaudeLineProc = procedure(const ALine: string) of object;

  TClaudeSSEStream = class(TStream)
  private
    FBuf: TBytes;       // unconsumed bytes (partial line tail)
    FAll: TBytes;       // every byte received (for error-body parsing)
    FLineProc: TClaudeLineProc;
    procedure ProcessBuffer;
  public
    constructor Create(ALineProc: TClaudeLineProc);
    function Write(const Buffer; Count: Longint): Longint; override;
    function Read(var Buffer; Count: Longint): Longint; override;
    function Seek(const Offset: Int64; Origin: TSeekOrigin): Int64; override;
    procedure Flush;
    function ContentAsString: string;
  end;

constructor TClaudeSSEStream.Create(ALineProc: TClaudeLineProc);
begin
  inherited Create;
  FLineProc := ALineProc;
  SetLength(FBuf, 0);
  SetLength(FAll, 0);
end;

function TClaudeSSEStream.Read(var Buffer; Count: Longint): Longint;
begin
  Result := 0;
end;

function TClaudeSSEStream.Seek(const Offset: Int64; Origin: TSeekOrigin): Int64;
begin
  Result := 0;
end;

function TClaudeSSEStream.Write(const Buffer; Count: Longint): Longint;
var
  OldLen: Integer;
begin
  if Count > 0 then
  begin
    OldLen := Length(FBuf);
    SetLength(FBuf, OldLen + Count);
    Move(Buffer, FBuf[OldLen], Count);

    OldLen := Length(FAll);
    SetLength(FAll, OldLen + Count);
    Move(Buffer, FAll[OldLen], Count);

    ProcessBuffer;
  end;
  Result := Count;
end;

procedure TClaudeSSEStream.ProcessBuffer;
var
  I, LineStart, LineLen: Integer;
  LineBytes: TBytes;
  Line: string;
begin
  // Newline ($0A) is a single byte in UTF-8 and never appears inside a
  // multi-byte sequence, so splitting on it cannot corrupt characters.
  LineStart := 0;
  I := 0;
  while I < Length(FBuf) do
  begin
    if FBuf[I] = 10 then // \n
    begin
      LineLen := I - LineStart;
      // Drop a trailing \r if present.
      if (LineLen > 0) and (FBuf[LineStart + LineLen - 1] = 13) then
        Dec(LineLen);
      SetLength(LineBytes, LineLen);
      if LineLen > 0 then
        Move(FBuf[LineStart], LineBytes[0], LineLen);
      Line := TEncoding.UTF8.GetString(LineBytes);
      if Assigned(FLineProc) then
        FLineProc(Line);
      LineStart := I + 1;
    end;
    Inc(I);
  end;

  // Keep the unconsumed tail.
  if LineStart > 0 then
  begin
    LineLen := Length(FBuf) - LineStart;
    if LineLen > 0 then
      Move(FBuf[LineStart], FBuf[0], LineLen);
    SetLength(FBuf, LineLen);
  end;
end;

procedure TClaudeSSEStream.Flush;
var
  Line: string;
begin
  if Length(FBuf) > 0 then
  begin
    Line := TEncoding.UTF8.GetString(FBuf);
    SetLength(FBuf, 0);
    if Assigned(FLineProc) then
      FLineProc(Line);
  end;
end;

function TClaudeSSEStream.ContentAsString: string;
begin
  if Length(FAll) > 0 then
    Result := TEncoding.UTF8.GetString(FAll)
  else
    Result := '';
end;

{ ------------------------------------------------------------------ }
{  TClaudeMessage                                                     }
{ ------------------------------------------------------------------ }

class function TClaudeMessage.Create(ARole: TClaudeRole; const AContent: string): TClaudeMessage;
begin
  Result.Role := ARole;
  Result.Content := AContent;
end;

{ ------------------------------------------------------------------ }
{  TClaudeClient                                                      }
{ ------------------------------------------------------------------ }

constructor TClaudeClient.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  FModel := CLAUDE_DEFAULT_MODEL;
  FMaxTokens := CLAUDE_DEFAULT_MAX_TOKENS;
  FAnthropicVersion := CLAUDE_DEFAULT_VERSION;
  FBaseURL := CLAUDE_DEFAULT_BASE_URL;
  FTimeoutMS := CLAUDE_DEFAULT_TIMEOUT_MS;
  FMessages := TList<TClaudeMessage>.Create;
end;

destructor TClaudeClient.Destroy;
begin
  FMessages.Free;
  inherited Destroy;
end;

function TClaudeClient.GetMessageCount: Integer;
begin
  Result := FMessages.Count;
end;

procedure TClaudeClient.AddUserMessage(const AContent: string);
begin
  FMessages.Add(TClaudeMessage.Create(crUser, AContent));
end;

procedure TClaudeClient.AddAssistantMessage(const AContent: string);
begin
  FMessages.Add(TClaudeMessage.Create(crAssistant, AContent));
end;

procedure TClaudeClient.ClearConversation;
begin
  FMessages.Clear;
end;

function TClaudeClient.SnapshotConversation: TArray<TClaudeMessage>;
begin
  Result := FMessages.ToArray;
end;

function TClaudeClient.BuildBody(const AMessages: array of TClaudeMessage;
  AStream: Boolean): string;
var
  Root, MsgObj: TJSONObject;
  MsgArr: TJSONArray;
  I: Integer;
begin
  Root := TJSONObject.Create;
  try
    Root.AddPair('model', FModel);
    Root.AddPair('max_tokens', TJSONNumber.Create(FMaxTokens));

    if FSystemPrompt <> '' then
      Root.AddPair('system', FSystemPrompt);

    if AStream then
      Root.AddPair('stream', TJSONBool.Create(True));

    MsgArr := TJSONArray.Create;
    for I := Low(AMessages) to High(AMessages) do
    begin
      MsgObj := TJSONObject.Create;
      MsgObj.AddPair('role', RoleToStr(AMessages[I].Role));
      MsgObj.AddPair('content', AMessages[I].Content);
      MsgArr.AddElement(MsgObj);
    end;
    Root.AddPair('messages', MsgArr);

    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

function TClaudeClient.CreateConfiguredClient: THTTPClient;
begin
  Result := THTTPClient.Create;
  // Timeout properties were introduced in Delphi 10.3 Rio (CompilerVersion 33).
  // On 10.2 Tokyo they don't exist, so guard them out.
  {$IF CompilerVersion >= 33.0}
  Result.ConnectionTimeout := FTimeoutMS;
  Result.ResponseTimeout := FTimeoutMS;
  Result.SendTimeout := FTimeoutMS;
  {$IFEND}
end;

function TClaudeClient.DoPost(const ABody: string; AReceiveStream: TStream): IHTTPResponse;
var
  LClient: THTTPClient;
  LBody: TStringStream;
  LHeaders: TNetHeaders;
  LURL: string;
begin
  if FAPIKey = '' then
    raise EClaudeError.Create('Claude: APIKey is not set.');

  LURL := FBaseURL;
  if LURL.EndsWith('/') then
    LURL := LURL.Substring(0, LURL.Length - 1);
  LURL := LURL + '/v1/messages';

  LHeaders := [
    TNameValuePair.Create('x-api-key', FAPIKey),
    TNameValuePair.Create('anthropic-version', FAnthropicVersion),
    TNameValuePair.Create('content-type', 'application/json'),
    TNameValuePair.Create('accept', 'application/json')
  ];

  LClient := CreateConfiguredClient;
  try
    LBody := TStringStream.Create(ABody, TEncoding.UTF8);
    try
      Result := LClient.Post(LURL, LBody, AReceiveStream, LHeaders);
    finally
      LBody.Free;
    end;
  finally
    LClient.Free;
  end;
end;

function TClaudeClient.ParseResponse(const ABody: string; AStatusCode: Integer): TClaudeResponse;
var
  JV: TJSONValue;
  Root, Item, UsageObj, ErrObj: TJSONObject;
  ContentArr: TJSONArray;
  I: Integer;
  TopType: string;
begin
  FillChar(Result, SizeOf(Result), 0);
  Result.StatusCode := AStatusCode;
  Result.RawJSON := ABody;
  Result.Text := '';

  JV := nil;
  if ABody <> '' then
    JV := TJSONObject.ParseJSONValue(ABody);

  try
    if not (JV is TJSONObject) then
    begin
      Result.Success := False;
      Result.ErrorType := 'parse_error';
      Result.ErrorMessage := Format('Unexpected response (HTTP %d).', [AStatusCode]);
      Exit;
    end;

    Root := TJSONObject(JV);
    TopType := JStr(Root, 'type');

    if (TopType = 'error') or (AStatusCode >= 400) then
    begin
      Result.Success := False;
      ErrObj := JObj(Root, 'error');
      if ErrObj <> nil then
      begin
        Result.ErrorType := JStr(ErrObj, 'type');
        Result.ErrorMessage := JStr(ErrObj, 'message');
      end;
      if Result.ErrorMessage = '' then
        Result.ErrorMessage := Format('HTTP %d', [AStatusCode]);
      Exit;
    end;

    Result.Success := True;
    Result.Model := JStr(Root, 'model');
    Result.StopReason := JStr(Root, 'stop_reason');

    if Root.GetValue('content') is TJSONArray then
    begin
      ContentArr := TJSONArray(Root.GetValue('content'));
      for I := 0 to ContentArr.Count - 1 do
        if ContentArr.Items[I] is TJSONObject then
        begin
          Item := TJSONObject(ContentArr.Items[I]);
          if JStr(Item, 'type') = 'text' then
            Result.Text := Result.Text + JStr(Item, 'text');
        end;
    end;

    UsageObj := JObj(Root, 'usage');
    if UsageObj <> nil then
    begin
      Result.Usage.InputTokens := JInt(UsageObj, 'input_tokens');
      Result.Usage.OutputTokens := JInt(UsageObj, 'output_tokens');
    end;
  finally
    JV.Free;
  end;
end;

function TClaudeClient.SendMessages(const AMessages: array of TClaudeMessage): TClaudeResponse;
var
  LResp: IHTTPResponse;
  LBody: string;
begin
  LBody := BuildBody(AMessages, False);
  try
    LResp := DoPost(LBody, nil);
    Result := ParseResponse(LResp.ContentAsString(TEncoding.UTF8), LResp.StatusCode);
  except
    on E: EClaudeError do
      raise;
    on E: Exception do
    begin
      FillChar(Result, SizeOf(Result), 0);
      Result.Success := False;
      Result.ErrorType := 'connection_error';
      Result.ErrorMessage := E.Message;
    end;
  end;
end;

function TClaudeClient.SendMessage(const APrompt: string): TClaudeResponse;
var
  Msgs: array [0 .. 0] of TClaudeMessage;
begin
  Msgs[0] := TClaudeMessage.Create(crUser, APrompt);
  Result := SendMessages(Msgs);
end;

function TClaudeClient.Ask(const APrompt: string): string;
var
  R: TClaudeResponse;
  E: EClaudeError;
begin
  R := SendMessage(APrompt);
  if not R.Success then
  begin
    E := EClaudeError.Create(R.ErrorMessage);
    E.ErrorType := R.ErrorType;
    E.StatusCode := R.StatusCode;
    raise E;
  end;
  Result := R.Text;
end;

function TClaudeClient.Send: TClaudeResponse;
begin
  Result := SendMessages(SnapshotConversation);
  if Result.Success then
    AddAssistantMessage(Result.Text);
end;

function TClaudeClient.Chat(const APrompt: string): string;
var
  R: TClaudeResponse;
  E: EClaudeError;
begin
  AddUserMessage(APrompt);
  R := Send;
  if not R.Success then
  begin
    E := EClaudeError.Create(R.ErrorMessage);
    E.ErrorType := R.ErrorType;
    E.StatusCode := R.StatusCode;
    raise E;
  end;
  Result := R.Text;
end;

procedure TClaudeClient.HandleStreamLine(const ALine: string);
var
  L, Data, T, DeltaText: string;
  JV: TJSONValue;
  JO, DeltaObj, MsgObj, UsageObj: TJSONObject;
begin
  L := ALine.Trim;
  if (L = '') or (not L.StartsWith('data:')) then
    Exit;

  Data := L.Substring(5).Trim;
  if (Data = '') or (Data = '[DONE]') then
    Exit;

  JV := TJSONObject.ParseJSONValue(Data);
  if not (JV is TJSONObject) then
  begin
    JV.Free;
    Exit;
  end;

  try
    JO := TJSONObject(JV);
    T := JStr(JO, 'type');

    if T = 'content_block_delta' then
    begin
      DeltaObj := JObj(JO, 'delta');
      if (DeltaObj <> nil) and (JStr(DeltaObj, 'type') = 'text_delta') then
      begin
        DeltaText := JStr(DeltaObj, 'text');
        FStreamResult.Text := FStreamResult.Text + DeltaText;
        if Assigned(FOnStreamText) then
          FOnStreamText(Self, DeltaText);
      end;
    end
    else if T = 'message_start' then
    begin
      MsgObj := JObj(JO, 'message');
      if MsgObj <> nil then
      begin
        FStreamResult.Model := JStr(MsgObj, 'model');
        UsageObj := JObj(MsgObj, 'usage');
        if UsageObj <> nil then
          FStreamResult.Usage.InputTokens := JInt(UsageObj, 'input_tokens');
      end;
    end
    else if T = 'message_delta' then
    begin
      DeltaObj := JObj(JO, 'delta');
      if DeltaObj <> nil then
        FStreamResult.StopReason := JStr(DeltaObj, 'stop_reason');
      UsageObj := JObj(JO, 'usage');
      if UsageObj <> nil then
        FStreamResult.Usage.OutputTokens := JInt(UsageObj, 'output_tokens');
    end;
  finally
    JV.Free;
  end;
end;

function TClaudeClient.SendStreaming(const APrompt: string): TClaudeResponse;
var
  Msgs: array [0 .. 0] of TClaudeMessage;
  LBody: string;
  LStream: TClaudeSSEStream;
  LResp: IHTTPResponse;
begin
  FillChar(FStreamResult, SizeOf(FStreamResult), 0);
  FStreamResult.Text := '';
  FStreamResult.Success := True;

  Msgs[0] := TClaudeMessage.Create(crUser, APrompt);
  LBody := BuildBody(Msgs, True);

  LStream := TClaudeSSEStream.Create(HandleStreamLine);
  try
    try
      LResp := DoPost(LBody, LStream);
      LStream.Flush;
      FStreamResult.StatusCode := LResp.StatusCode;

      if LResp.StatusCode >= 400 then
        // Error responses arrive as a single JSON body, not SSE.
        Result := ParseResponse(LStream.ContentAsString, LResp.StatusCode)
      else
        Result := FStreamResult;
    except
      on E: EClaudeError do
        raise;
      on E: Exception do
      begin
        Result := FStreamResult;
        Result.Success := False;
        Result.ErrorType := 'connection_error';
        Result.ErrorMessage := E.Message;
      end;
    end;
  finally
    LStream.Free;
  end;
end;

end.
