package com.joanathanps.battlearena.database;

import java.util.List;

/**
 * Online match results. A match is started on the server so the server can check the result
 * against its own clock; the server computes the score. Implementations never throw.
 */
public interface MatchResultsRepository {

    boolean isConnected();

    /** Starts the server-side match clock. The callback may run on a network thread. */
    void startMatch(String difficulty, MatchStartCallback callback);

    /** Fire-and-forget. Does nothing if the match never got a run id. */
    void submitMatch(String runId, String playerName, int kills, int survivalTimeSeconds, boolean won);

    /** Callbacks may run on a network thread. */
    void getLeaderboard(int limit, LeaderboardCallback callback);

    interface MatchStartCallback {
        void onStarted(String runId);
    }

    interface LeaderboardCallback {
        void onSuccess(List<MatchResult> results);

        void onFailure(String errorMessage);
    }
}
