using System;
using System.Collections.Generic;
using System.Text;

namespace DetoxifySh
{
    /// <summary>
    /// Probabilities from 0 to 1 that the text is each of these. Which there are depends on the
    /// model: the default model (<c>original</c>) has the first six, <c>unbiased</c> has all seven,
    /// and another may have only <see cref="Toxicity"/>, the rest then being null.
    /// </summary>
    public sealed class Scores : IEquatable<Scores>
    {
        /// <summary>Creates scores. One the model does not return is null.</summary>
        public Scores(double toxicity, double? severeToxicity = null, double? obscene = null, double? threat = null, double? insult = null, double? identityAttack = null)
        {
            Toxicity = toxicity;
            SevereToxicity = severeToxicity;
            Obscene = obscene;
            Threat = threat;
            Insult = insult;
            IdentityAttack = identityAttack;
        }

        /// <summary>Creates scores with the seventh, <c>sexual_explicit</c>. One the model does not return is null.</summary>
        // Its own constructor, with nothing optional, and not a seventh optional parameter of the
        // one above: that would be a different method to a program compiled against the six.
        public Scores(double toxicity, double? severeToxicity, double? obscene, double? threat, double? insult, double? identityAttack, double? sexualExplicit)
            : this(toxicity, severeToxicity, obscene, threat, insult, identityAttack)
        {
            SexualExplicit = sexualExplicit;
        }

        /// <summary><c>toxicity</c>: rude, abusive or disrespectful. Every model returns it.</summary>
        public double Toxicity { get; }

        /// <summary><c>severe_toxicity</c>: intensely hateful, aggressive or abusive. Null when the model does not return it.</summary>
        public double? SevereToxicity { get; }

        /// <summary><c>obscene</c>: swearing, profanity or other vulgar language. Null when the model does not return it.</summary>
        public double? Obscene { get; }

        /// <summary><c>threat</c>: a wish or intent to harm a person or group. Null when the model does not return it.</summary>
        public double? Threat { get; }

        /// <summary><c>insult</c>: demeaning or derogatory towards a person or group. Null when the model does not return it.</summary>
        public double? Insult { get; }

        /// <summary><c>identity_attack</c>: abuse aimed at people for who they are. Null when the model does not return it.</summary>
        public double? IdentityAttack { get; }

        /// <summary><c>sexual_explicit</c>: explicit sexual content. Null when the model does not return it.</summary>
        public double? SexualExplicit { get; }

        /// <inheritdoc />
        public bool Equals(Scores? other) =>
            other is not null
            && Toxicity.Equals(other.Toxicity)
            && SevereToxicity.Equals(other.SevereToxicity)
            && Obscene.Equals(other.Obscene)
            && Threat.Equals(other.Threat)
            && Insult.Equals(other.Insult)
            && IdentityAttack.Equals(other.IdentityAttack)
            && SexualExplicit.Equals(other.SexualExplicit);

        /// <inheritdoc />
        public override bool Equals(object? obj) => Equals(obj as Scores);

        /// <inheritdoc />
        public override int GetHashCode() =>
            (Toxicity, SevereToxicity, Obscene, Threat, Insult, IdentityAttack, SexualExplicit).GetHashCode();

        /// <summary>Names the scores the model returned, and no others.</summary>
        public override string ToString()
        {
            var text = new StringBuilder("Scores { toxicity = ").Append(Toxicity);
            void Add(string name, double? score)
            {
                if (score is double value) text.Append(", ").Append(name).Append(" = ").Append(value);
            }
            Add("severe_toxicity", SevereToxicity);
            Add("obscene", Obscene);
            Add("threat", Threat);
            Add("insult", Insult);
            Add("identity_attack", IdentityAttack);
            Add("sexual_explicit", SexualExplicit);
            return text.Append(" }").ToString();
        }
    }

    /// <summary>What one call of analyze may say for itself, in place of the client's settings.</summary>
    public sealed class AnalyzeOptions
    {
        /// <summary>
        /// The model to score this text with, in place of the client's (<see cref="DetoxifyOptions.Model"/>).
        /// Null leaves the client's in force.
        /// </summary>
        public string? Model { get; set; }
    }

    /// <summary>What the API made of one piece of text: the model that scored it, and the scores.</summary>
    public sealed class AnalyzeResult
    {
        /// <summary>Creates a result.</summary>
        public AnalyzeResult(string model, Scores scores)
        {
            Model = model;
            Scores = scores;
        }

        /// <summary>The model that produced the scores.</summary>
        public string Model { get; }

        /// <summary>The scores.</summary>
        public Scores Scores { get; }

        /// <inheritdoc />
        public override string ToString() => $"AnalyzeResult {{ Model = {Model}, Scores = {Scores} }}";
    }

    /// <summary>One problem with one field of a request, on <c>invalid_request</c>.</summary>
    public sealed class ErrorDetail
    {
        /// <summary>Creates a detail.</summary>
        public ErrorDetail(string path, string message)
        {
            Path = path;
            Message = message;
        }

        /// <summary>The field.</summary>
        public string Path { get; }

        /// <summary>What is wrong with it.</summary>
        public string Message { get; }
    }

    /// <summary>What a publishable key is locked to. Each is optional; the API applies its defaults to the rest.</summary>
    public sealed class PublishableKeyOptions
    {
        /// <summary>How long until the key expires, from a minute to a day, sent as whole seconds. Default an hour.</summary>
        public TimeSpan? ExpiresIn { get; set; }

        /// <summary>
        /// Origins the key may be used from, such as <c>https://app.example.com</c> or
        /// <c>https://*.example.com</c>. Browsers enforce this; a program can send any origin, so
        /// also keep the key short-lived or capped.
        /// </summary>
        public IReadOnlyList<string>? AllowedOrigins { get; set; }

        /// <summary>Locks the key to one device: the <see cref="DetoxifySh.DeviceKey.Thumbprint"/> of the device key it made.</summary>
        public string? DeviceKey { get; set; }

        /// <summary>The most units the key may use in its life.</summary>
        public long? MaxUnits { get; set; }

        /// <summary>Your own name for whoever the key is for, shown beside its usage. No personal data.</summary>
        public string? Label { get; set; }
    }

    /// <summary>A publishable key, as <see cref="IDetoxifyClient.CreatePublishableKeyAsync"/> returns it.</summary>
    public sealed class PublishableKey
    {
        /// <summary>Creates a publishable key.</summary>
        public PublishableKey(string id, string key, string expiresAt, IReadOnlyList<string>? allowedOrigins = null, string? deviceKey = null, long? maxUnits = null, string? label = null)
        {
            Id = id;
            Key = key;
            ExpiresAt = expiresAt;
            AllowedOrigins = allowedOrigins;
            DeviceKey = deviceKey;
            MaxUnits = maxUnits;
            Label = label;
        }

        /// <summary>The key's id, which its usage is listed under. Not a credential.</summary>
        public string Id { get; }

        /// <summary>The key itself (<c>dtxp_…</c>): what you send to the browser or device.</summary>
        public string Key { get; }

        /// <summary>When it stops working, ISO 8601, as the API wrote it.</summary>
        public string ExpiresAt { get; }

        /// <summary>The origins it may be used from, or null for any.</summary>
        public IReadOnlyList<string>? AllowedOrigins { get; }

        /// <summary>The thumbprint of the device key it is locked to, or null.</summary>
        public string? DeviceKey { get; }

        /// <summary>The most units it may use, or null for no cap of its own.</summary>
        public long? MaxUnits { get; }

        /// <summary>The label it was given, or null.</summary>
        public string? Label { get; }

        /// <summary>Names the key by its id only: the key itself is a credential, and this ends up in logs.</summary>
        public override string ToString() => $"PublishableKey {{ Id = {Id}, ExpiresAt = {ExpiresAt} }}";
    }

    /// <summary>What <see cref="IDetoxifyClient.SubmitAsync"/> answers with: where the result will be.</summary>
    public sealed class Submission
    {
        /// <summary>Creates a submission.</summary>
        public Submission(string id, string status, string environment)
        {
            Id = id;
            Status = status;
            Environment = environment;
        }

        /// <summary>The result's id: what <see cref="IDetoxifyClient.GetResultAsync"/> takes, and what a webhook's delivery names.</summary>
        public string Id { get; }

        /// <summary>Always <c>pending</c>: the text has been taken, not scored.</summary>
        public string Status { get; }

        /// <summary>The environment whose webhooks are sent the result.</summary>
        public string Environment { get; }

        /// <inheritdoc />
        public override string ToString() => $"Submission {{ Id = {Id}, Status = {Status}, Environment = {Environment} }}";
    }

    /// <summary>Where the result of an asynchronous call stands.</summary>
    public enum AsyncResultStatus
    {
        /// <summary><c>pending</c>: not scored yet.</summary>
        Pending,

        /// <summary><c>completed</c>: scored; <see cref="AsyncResult.Result"/> has the scores.</summary>
        Completed,

        /// <summary><c>failed</c>: it could not be scored; <see cref="AsyncResult.Error"/> says why.</summary>
        Failed,
    }

    /// <summary>Why a text could not be scored: one of the API's error codes, and its meaning.</summary>
    public sealed class ResultError
    {
        /// <summary>Creates the reason.</summary>
        public ResultError(string code, string message)
        {
            Code = code;
            Message = message;
        }

        /// <summary>The API's stable error code, such as <c>analysis_timeout</c>.</summary>
        public string Code { get; }

        /// <summary>What it means, for people. It may change: branch on the code.</summary>
        public string Message { get; }

        /// <inheritdoc />
        public override string ToString() => $"ResultError {{ Code = {Code}, Message = {Message} }}";
    }

    /// <summary>
    /// The result of an asynchronous call, as <see cref="IDetoxifyClient.GetResultAsync"/> finds it:
    /// not scored yet, scored, or failed. Tell them apart by <see cref="Status"/>.
    /// </summary>
    public sealed class AsyncResult
    {
        /// <summary>Creates a result.</summary>
        public AsyncResult(string id, AsyncResultStatus status, AnalyzeResult? result = null, ResultError? error = null)
        {
            Id = id;
            Status = status;
            Result = result;
            Error = error;
        }

        /// <summary>The result's id.</summary>
        public string Id { get; }

        /// <summary>Pending, completed or failed.</summary>
        public AsyncResultStatus Status { get; }

        /// <summary>What analyze would have answered, when completed; otherwise null.</summary>
        public AnalyzeResult? Result { get; }

        /// <summary>Why it could not be scored, when failed; otherwise null.</summary>
        public ResultError? Error { get; }

        /// <inheritdoc />
        public override string ToString() => $"AsyncResult {{ Id = {Id}, Status = {Status} }}";
    }

    /// <summary>What a webhook's delivery says happened: a result is ready, or the call could not be scored.</summary>
    public sealed class WebhookEvent
    {
        /// <summary>Creates an event.</summary>
        public WebhookEvent(string id, string type, string created, string environment, string resultId, AnalyzeResult? result = null, ResultError? error = null)
        {
            Id = id;
            Type = type;
            Created = created;
            Environment = environment;
            ResultId = resultId;
            Result = result;
            Error = error;
        }

        /// <summary>This delivery's id, the same on every retry: drop one you have already handled.</summary>
        public string Id { get; }

        /// <summary><c>analysis.completed</c> or <c>analysis.failed</c>; or a type newer than this client, as sent.</summary>
        public string Type { get; }

        /// <summary>When the result was ready, ISO 8601, as the API wrote it.</summary>
        public string Created { get; }

        /// <summary>The environment the call named.</summary>
        public string Environment { get; }

        /// <summary>The id the call was answered with (<see cref="Submission.Id"/>).</summary>
        public string ResultId { get; }

        /// <summary>The scores, on <c>analysis.completed</c>: what analyze would have answered. Otherwise null.</summary>
        public AnalyzeResult? Result { get; }

        /// <summary>Why, on <c>analysis.failed</c>. Otherwise null.</summary>
        public ResultError? Error { get; }

        /// <inheritdoc />
        public override string ToString() => $"WebhookEvent {{ Id = {Id}, Type = {Type}, ResultId = {ResultId} }}";
    }
}
