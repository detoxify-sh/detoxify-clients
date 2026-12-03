using System;

namespace DetoxifySh
{
    /// <summary>Probabilities from 0 to 1 that the text is each of these.</summary>
    public sealed class Scores : IEquatable<Scores>
    {
        /// <summary>Creates scores.</summary>
        public Scores(double toxicity, double severeToxicity, double obscene, double threat, double insult, double identityAttack)
        {
            Toxicity = toxicity;
            SevereToxicity = severeToxicity;
            Obscene = obscene;
            Threat = threat;
            Insult = insult;
            IdentityAttack = identityAttack;
        }

        /// <summary><c>toxicity</c>: rude, abusive or disrespectful.</summary>
        public double Toxicity { get; }

        /// <summary><c>severe_toxicity</c>: intensely hateful, aggressive or abusive.</summary>
        public double SevereToxicity { get; }

        /// <summary><c>obscene</c>: swearing, profanity or other vulgar language.</summary>
        public double Obscene { get; }

        /// <summary><c>threat</c>: a wish or intent to harm a person or group.</summary>
        public double Threat { get; }

        /// <summary><c>insult</c>: demeaning or derogatory towards a person or group.</summary>
        public double Insult { get; }

        /// <summary><c>identity_attack</c>: abuse aimed at people for who they are.</summary>
        public double IdentityAttack { get; }

        /// <inheritdoc />
        public bool Equals(Scores? other) =>
            other is not null
            && Toxicity.Equals(other.Toxicity)
            && SevereToxicity.Equals(other.SevereToxicity)
            && Obscene.Equals(other.Obscene)
            && Threat.Equals(other.Threat)
            && Insult.Equals(other.Insult)
            && IdentityAttack.Equals(other.IdentityAttack);

        /// <inheritdoc />
        public override bool Equals(object? obj) => Equals(obj as Scores);

        /// <inheritdoc />
        public override int GetHashCode() =>
            (Toxicity, SevereToxicity, Obscene, Threat, Insult, IdentityAttack).GetHashCode();

        /// <inheritdoc />
        public override string ToString() =>
            $"Scores {{ toxicity = {Toxicity}, severe_toxicity = {SevereToxicity}, obscene = {Obscene}, threat = {Threat}, insult = {Insult}, identity_attack = {IdentityAttack} }}";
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
}
